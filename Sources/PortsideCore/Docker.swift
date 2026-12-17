import Foundation

// Docker Desktop publishes every container port from one host process
// (`com.docker.backend`), so ten containers look like ten identical rows to
// `lsof` and `ps`. The host-port → container mapping only exists inside Docker.

/// The container behind a published host port.
public struct DockerContainer: Equatable {
    /// What the API addresses the container by, for stopping it.
    public let id: String
    public let name: String
    public let image: String
    /// Compose's own view of the container, when it was started by compose:
    /// which stack, which service in it, and the directory the stack lives in.
    public let project: String?
    public let service: String?
    public let workingDir: String?
    /// The branch checked out where the stack lives, filled in by the scanner.
    public var branch: String?
    /// When Docker created it, to find the session that did.
    public let created: Date?
    /// Where the agent session that ran `docker run` for it was working.
    /// Filled in by the scanner for containers without compose labels.
    public var creatorDir: String?

    public init(id: String = "", name: String, image: String,
                project: String? = nil, service: String? = nil, workingDir: String? = nil,
                created: Date? = nil) {
        self.created = created
        self.id = id
        self.name = name
        self.image = image
        self.project = project
        self.service = service
        self.workingDir = workingDir
    }
}

/// Parse Docker's `GET /containers/json` body into hostPort → container.
/// A container publishing the same port on IPv4 and IPv6 yields one entry.
public func parseDockerContainers(fromJSON json: String) -> [Int: DockerContainer] {
    guard let data = json.data(using: .utf8),
          let containers = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { return [:] }

    var byPort: [Int: DockerContainer] = [:]
    for container in containers {
        // Names are API-style with a leading slash: ["/damascus-postgres-1"]
        let rawName = (container["Names"] as? [String])?.first ?? ""
        let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
        guard !name.isEmpty else { continue }
        let image = container["Image"] as? String ?? ""
        let labels = container["Labels"] as? [String: String] ?? [:]

        for port in container["Ports"] as? [[String: Any]] ?? [] {
            guard port["Type"] as? String == "tcp",
                  let hostPort = port["PublicPort"] as? Int
            else { continue }
            byPort[hostPort] = DockerContainer(
                id: container["Id"] as? String ?? "",
                name: name, image: image,
                project: labels["com.docker.compose.project"],
                service: labels["com.docker.compose.service"],
                workingDir: labels["com.docker.compose.project.working_dir"],
                created: (container["Created"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            )
        }
    }
    return byPort
}

/// Published container ports, or empty when Docker isn't running.
///
/// Read over Docker's local unix socket with `curl` rather than the `docker`
/// CLI: a login-launched GUI app inherits a minimal PATH that doesn't include
/// `/usr/local/bin`, so `docker` would work in a terminal and silently fail in
/// the real app. `/usr/bin/curl` is always present.
// ponytail: spawning curl costs ~35ms per scan; swap for an NWConnection to the
// socket if it ever shows up in a profile.
func dockerContainers() async -> [Int: DockerContainer] {
    guard let socket = dockerSocket() else { return [:] }
    let out = await Shell.run("/usr/bin/curl", [
        "-s", "--max-time", "2",
        "--unix-socket", socket,
        "http://localhost/containers/json",
    ])
    return parseDockerContainers(fromJSON: out)
}

private func dockerSocket() -> String? {
    [
        NSHomeDirectory() + "/.docker/run/docker.sock",   // Docker Desktop
        "/var/run/docker.sock",                           // colima, OrbStack, symlink
    ].first { FileManager.default.fileExists(atPath: $0) }
}

/// Stops one container, or kills it with `force`. Signalling the pid behind a
/// published port instead would take Docker itself down: every container's
/// ports belong to the one `com.docker.backend` process, so "kill" on a single
/// row used to stop every container on the machine.
public func stopContainer(id: String, force: Bool) async -> KillOutcome {
    guard let socket = dockerSocket() else { return .failed("Docker isn't running") }
    let action = force ? "kill" : "stop?t=10"   // stop: SIGTERM, SIGKILL after 10s
    let code = await Shell.run("/usr/bin/curl", [
        "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "20",
        "-X", "POST", "--unix-socket", socket,
        "http://localhost/containers/\(id)/\(action)",
    ])
    switch code {
    case "204", "304": return force ? .forced : .terminated   // 304: already stopped
    default: return .failed("Docker answered \(code.isEmpty ? "nothing" : code)")
    }
}

/// What a container row leads with: the workspace the user knows, then what
/// the container is within it.
///
/// 1. A compose stack inside a Conductor workspace: `GMaps link/postgres`.
///    `chennai-postgres-1` is compose's construction from the directory, so a
///    renamed workspace never appears in it. Outside one, the branch its
///    directory has checked out says what it's for: `Gmaps analytics api/postgres`.
/// 2. A container named after a ticket whose branch Conductor knows:
///    `che1341-pg` → `Better MKT attribution/pg`. Agents name throwaway
///    containers this way, and a bare ticket number says nothing.
/// 3. Any other compose stack: its directory, then compose's project name.
/// 4. A plain `docker run` container keeps its own name.
public func dockerRowName(_ container: DockerContainer, workspaces: ConductorWorkspaces) -> String {
    let service = container.service.flatMap { $0.isEmpty ? nil : $0 }

    if let service, let dir = container.workingDir,
       let workspace = conductorWorkspace(for: dir, names: workspaces.names) {
        return "\(workspace.name)/\(service)"
    }
    if let service, let branch = container.branch, branchTicket(branch) != nil {
        return "\(branchTitle(branch))/\(service)"
    }
    // `docker run` from an agent session: the workspace it ran in, then what
    // the container is — its name without the ticket it's prefixed with
    if service == nil, let dir = container.creatorDir,
       let workspace = conductorWorkspace(for: dir, names: workspaces.names)?.name ?? checkoutName(cwd: dir) {
        let rest = nameTicket(container.name)?.rest ?? ""
        return "\(workspace)/\(rest.isEmpty ? container.name : rest)"
    }
    if let (ticket, rest) = ticketed(container, workspaces) {
        let what = service ?? rest
        return what.isEmpty ? ticket.name : "\(ticket.name)/\(what)"
    }
    guard let service else { return container.name }
    let stack = containerDirectory(container).flatMap { checkoutName(cwd: $0) } ?? container.project
    guard let stack, !stack.isEmpty else { return container.name }
    return "\(stack)/\(service)"
}

/// Why the container is probably left over, or nil: the Conductor workspace
/// it belongs to, by directory or by ticket, is archived. A missing compose
/// directory doesn't count — a long-lived stack outlives its checkout and is
/// still in use.
public func dockerOrphanReason(_ container: DockerContainer, workspaces: ConductorWorkspaces) -> String? {
    if let dir = container.workingDir ?? container.creatorDir, workspaces.isArchived(dir) {
        return "Its Conductor workspace is archived."
    }
    if let (ticket, _) = ticketed(container, workspaces), ticket.archived {
        return "Its Conductor workspace, \(ticket.name), is archived."
    }
    return nil
}

private func ticketed(_ c: DockerContainer, _ w: ConductorWorkspaces)
    -> (ConductorWorkspaces.Ticketed, rest: String)? {
    for name in [c.project, c.name].compactMap({ $0 }) {
        if let (key, rest) = nameTicket(name), let ticket = w.byTicket[key] { return (ticket, rest) }
    }
    return nil
}

/// The directory to open for a container: where its compose file lives, but
/// stepping out of a hidden subdirectory — a stack kept in `<checkout>/.context`
/// should open the checkout, not the dotfolder. Nil when the container wasn't
/// started by compose, since the Docker helper's own storage is no use to anyone.
public func containerDirectory(_ container: DockerContainer) -> String? {
    guard let dir = container.workingDir ?? container.creatorDir, !dir.isEmpty else { return nil }
    let parts = dir.split(separator: "/").map(String.init)
    guard let leaf = parts.last, leaf.hasPrefix("."), parts.count > 1 else { return dir }
    return "/" + parts.dropLast().joined(separator: "/")
}
