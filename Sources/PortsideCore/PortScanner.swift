import Foundation
import Darwin

/// Per-PID enrichment that doesn't change over a process's lifetime, cached so
/// we don't re-shell on every 2s refresh.
private struct ProcessInfo_ {
    var cwd: String?
    var command: String?
    var execPath: String
    var displayName: String
    var runtime: String?
    var packageName: String?
    var startedAt: Date?
    /// Kernel start time, used only to tell a recycled pid from the original.
    /// nil for pids libproc won't answer for (root-owned) — those just keep
    /// their cache entry, which is what the old code did for every pid.
    var procStart: Date?
}

/// Runs `lsof`, parses, enriches, and applies the system-daemon filter.
/// An actor so the per-PID cache is touched from one place; all shelling is
/// async and off the main thread.
public actor PortScanner {
    private var cache: [Int: ProcessInfo_] = [:]
    private let homeDir = NSHomeDirectory()

    public init() {}

    /// Full scan. `showSystem` keeps daemons in the result when true.
    public func scan(showSystem: Bool) async -> [Listener] {
        let lsofOut = await Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN"])
        var listeners = parseListeners(from: lsofOut)
        guard !listeners.isEmpty else { evictStalePIDs(alive: []); return [] }

        let pids = Array(Set(listeners.map(\.pid)))
        evictStalePIDs(alive: Set(pids))
        await ensureCached(pids: pids)

        // one socket read resolves every Docker-published port at once. The
        // runtime comes from the cache: listeners aren't enriched until below.
        let anyDocker = pids.contains { cache[$0]?.runtime == "Docker" }
        let containers = anyDocker ? await dockerContainers() : [:]

        // only pay for the lookup when something actually runs from a workspace —
        // for a container that's the stack's directory, not the host process's
        let workspaceRoot = "/conductor/workspaces/"
        // — and for any container, which may be named after a workspace's ticket
        let anyWorkspace = pids.contains { cache[$0]?.cwd?.contains(workspaceRoot) == true }
            || !containers.isEmpty
        conductor = anyWorkspace ? await conductorWorkspaces() : ConductorWorkspaces()
        // a ticket no workspace carries any more may still have a local branch
        let unresolved = containers.values.contains { c in
            [c.project, c.name].compactMap { $0 }.contains { name in
                nameTicket(name).map { conductor.byTicket[$0.ticket] == nil } ?? false
            }
        }
        if unresolved {
            for (ticket, name) in await gitBranchTickets(conductor.repoRoots)
            where conductor.byTicket[ticket] == nil {
                conductor.byTicket[ticket] = .init(name: name, archived: false)
            }
        }
        let workspaceNames = conductor.names

        for i in listeners.indices {
            guard let info = cache[listeners[i].pid] else { continue }
            listeners[i].cwd = info.cwd
            listeners[i].command = info.command
            listeners[i].runtime = info.runtime
            listeners[i].packageName = info.packageName
            // recomputed per scan: a workspace rename must show up without a restart
            listeners[i].projectName = rowName(cwd: info.cwd, packageName: info.packageName,
                                               runtime: info.runtime, homeDir: homeDir,
                                               workspaceNames: workspaceNames)
            listeners[i].startedAt = info.startedAt
            if !info.displayName.isEmpty { listeners[i].processName = info.displayName }
            if info.runtime == "Android", let command = info.command {
                listeners[i].detail = androidEmulatorDetail(command: command)
            }
            if info.runtime == "Chrome", let command = info.command {
                listeners[i].detail = chromeDetail(command: command)
            }
        }

        for i in listeners.indices where listeners[i].runtime == "Docker" {
            guard var container = containers[listeners[i].port] else { continue }
            container.branch = container.workingDir.flatMap { checkedOutBranch($0) }
            if container.project == nil, let created = container.created {
                container.creatorDir = creatorDirectory(for: container, created: created)
            }
            listeners[i].projectName = dockerRowName(container, workspaces: conductor)
            listeners[i].orphanReason = dockerOrphanReason(container, workspaces: conductor)
            listeners[i].detail = container.image
            listeners[i].containerID = container.id.isEmpty ? nil : container.id
            // Terminal, Finder and the editors should land on the compose stack.
            // Without one there is nowhere useful to go, so drop the Docker
            // helper's own storage rather than offer to open it.
            listeners[i].cwd = containerDirectory(container)
        }

        for i in listeners.indices {
            listeners[i].isBackgroundApp = isBackgroundApp(cwd: listeners[i].cwd,
                                                           hasContainer: listeners[i].detail != nil,
                                                           homeDir: homeDir)
            // a dev server and its compose stack share a repository, so they
            // stop together; a Conductor workspace is a worktree, so it's one too
            guard let cwd = listeners[i].cwd, let root = repoRoot(of: cwd, homeDir: homeDir) else { continue }
            listeners[i].workspacePath = root
            listeners[i].workspaceName = conductorWorkspace(for: root, names: workspaceNames)?.name
                ?? (root as NSString).lastPathComponent
        }

        if !showSystem {
            listeners = listeners.filter { l in
                guard let info = cache[l.pid] else { return true }
                return !isSystemDaemon(user: l.user, execPath: info.execPath, processName: l.processName)
            }
        }
        return listeners
    }

    private func evictStalePIDs(alive: Set<Int>) {
        for pid in cache.keys where !alive.contains(pid) { cache[pid] = nil }
    }

    /// Conductor's display names, refreshed once per scan: renaming a workspace
    /// changes nothing on disk, so a cached name would never catch up.
    private var conductor = ConductorWorkspaces()
    /// Container id → where the session that started it was working; nil
    /// inside when no transcript names it. Never evicted: ids are never reused.
    private var creatorCache: [String: String?] = [:]

    /// What's known so far; the search itself runs in the background, once
    /// per container, so a scan never waits on it. The row is renamed on the
    /// scan after it finishes.
    private func creatorDirectory(for container: DockerContainer, created: Date) -> String? {
        if let known = creatorCache[container.id] { return known }
        creatorCache[container.id] = .some(nil)   // in flight: don't start another
        let (id, name) = (container.id, container.name)
        Task.detached(priority: .utility) { [weak self] in
            let dir = await containerCreatorDirectory(name: name, created: created)
            await self?.setCreator(dir, for: id)
        }
        return nil
    }

    private func setCreator(_ dir: String?, for id: String) { creatorCache[id] = .some(dir) }

    private func ensureCached(pids: [Int]) async {
        // a recycled pid gets a fresh start time — drop the previous tenant's info
        for pid in pids where cache[pid] != nil && cache[pid]?.procStart != processStartTime(pid) {
            cache[pid] = nil
        }
        let missing = pids.filter { cache[$0] == nil }
        guard !missing.isEmpty else { return }

        let pidList = missing.map(String.init).joined(separator: ",")
        // one ps call for command + start time; comm= gives the full exec path
        async let psOut = Shell.run("/bin/ps", ["-o", "pid=,lstart=,comm=", "-p", pidList])
        async let cwdOut = Shell.run("/usr/sbin/lsof", ["-a", "-p", pidList, "-d", "cwd", "-Fpn"])
        // one ps for the full argv (command=) keyed per pid
        async let argvOut = Shell.run("/bin/ps", ["-o", "pid=,command=", "-p", pidList])

        let psInfo = parsePS(await psOut)
        let cwds = parseCWD(await cwdOut)
        let argv = parseArgv(await argvOut)

        for pid in missing {
            let execPath = psInfo[pid]?.execPath ?? ""
            let command = argv[pid] ?? execPath
            let displayName = (execPath as NSString).lastPathComponent
            let cwd = cwds[pid]
            let pkgName = cwd.flatMap { readPackageName(cwd: $0) }
            let runtime = runtimeLabel(command: command, processName: displayName)
            cache[pid] = ProcessInfo_(
                cwd: cwd,
                command: command,
                execPath: execPath,
                displayName: displayName,
                runtime: runtime,
                packageName: pkgName,
                startedAt: psInfo[pid]?.startedAt,
                procStart: processStartTime(pid)
            )
        }
    }

    private func readPackageName(cwd: String) -> String? {
        let path = (cwd as NSString).appendingPathComponent("package.json")
        guard let json = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return parsePackageName(fromJSON: json)
    }
}

// MARK: - ps / lsof field parsing

/// Kernel start time for a pid — no shellout, so it's cheap enough to check
/// every scan. Returns nil when libproc denies the pid (root-owned processes),
/// which is why uptime still comes from `ps lstart` instead of this.
func processStartTime(_ pid: Int) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
}

private func parsePS(_ out: String) -> [Int: (execPath: String, startedAt: Date?)] {
    var result: [Int: (String, Date?)] = [:]
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.dateFormat = "EEE MMM d HH:mm:ss yyyy"

    for line in out.split(whereSeparator: \.isNewline) {
        // "PID Www Mmm DD HH:MM:SS YYYY /path/to/exec"
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 7, let pid = Int(tokens[0]) else { continue }
        let lstart = tokens[1...5].joined(separator: " ")
        let execPath = tokens[6...].joined(separator: " ")
        result[pid] = (execPath, fmt.date(from: lstart))
    }
    return result
}

private func parseArgv(_ out: String) -> [Int: String] {
    var result: [Int: String] = [:]
    for line in out.split(whereSeparator: \.isNewline) {
        let trimmed = line.drop(while: { $0 == " " })
        guard let space = trimmed.firstIndex(of: " "),
              let pid = Int(trimmed[..<space]) else { continue }
        result[pid] = String(trimmed[trimmed.index(after: space)...])
    }
    return result
}

/// Parse `lsof -Fpn` field output: lines start with `p<pid>` then `n<path>`.
private func parseCWD(_ out: String) -> [Int: String] {
    var result: [Int: String] = [:]
    var currentPID: Int?
    for line in out.split(whereSeparator: \.isNewline) {
        guard let tag = line.first else { continue }
        let value = String(line.dropFirst())
        switch tag {
        case "p": currentPID = Int(value)
        case "n": if let pid = currentPID { result[pid] = value }
        default: break
        }
    }
    return result
}
