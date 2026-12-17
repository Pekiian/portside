import Foundation

// Conductor keeps a workspace's display name in its own database and never
// renames the directory, so the folder `core/warsaw` belongs to a workspace its
// owner calls "Marketing". Reading the directory name shows a word they don't
// recognise — the rename only ever existed in Conductor's UI.

/// What Portside reads from Conductor's database.
public struct ConductorWorkspaces: Equatable {
    /// Workspace directory → the name the user gave it. Only renamed ones.
    public var names: [String: String] = [:]
    /// Directories of workspaces Conductor has archived.
    public var archived: Set<String> = []
    /// Ticket key (`che1341`) → the workspace whose branch carries it. Agents
    /// name containers after the ticket (`che1341-pg`), and nothing else ties
    /// a `docker run` container back to where it came from.
    public var byTicket: [String: Ticketed] = [:]
    /// The repositories Conductor manages, whose local branches can name a
    /// ticket no workspace carries any more.
    public var repoRoots: [String] = []

    public struct Ticketed: Equatable {
        public let name: String
        public let archived: Bool
    }

    public init() {}

    public func isArchived(_ dir: String) -> Bool {
        archived.contains { dir == $0 || dir.hasPrefix($0 + "/") }
    }
}

/// Empty when Conductor isn't installed or the schema moved.
func conductorWorkspaces() async -> ConductorWorkspaces {
    let db = NSHomeDirectory() + "/Library/Application Support/com.conductor.app/conductor.db"
    guard FileManager.default.fileExists(atPath: db) else { return ConductorWorkspaces() }

    // read-only URI so a running Conductor is never blocked or modified.
    // Oldest first, so a ticket reused by a newer workspace resolves to it.
    let out = await Shell.run("/usr/bin/sqlite3", [
        "-readonly", "-separator", fieldSeparator, "file:\(db)?mode=ro",
        "SELECT workspace_path, IFNULL(workspace_name, ''), IFNULL(directory_name, ''), "
            + "IFNULL(branch, ''), IFNULL(state, '') FROM workspaces ORDER BY updated_at;",
    ])
    var result = parseConductorWorkspaces(out)
    result.repoRoots = await Shell.run("/usr/bin/sqlite3", [
        "-readonly", "file:\(db)?mode=ro", "SELECT root_path FROM repos WHERE root_path != '';",
    ]).split(whereSeparator: \.isNewline).map(String.init)
    return result
}

/// Ticket → readable name, from the local branches of these repositories:
/// `CHE-1320/free-prompt-generation` names `che1320` "Free prompt generation".
/// A ticket with several branches names nothing: there's no telling which.
func gitBranchTickets(_ repos: [String]) async -> [String: String] {
    var found: [String: String?] = [:]
    for repo in repos {
        let out = await Shell.run("/usr/bin/git", ["-C", repo, "for-each-ref", "refs/heads",
                                                   "--format=%(refname:short)"])
        for branch in out.split(whereSeparator: \.isNewline).map(String.init) {
            guard let ticket = branchTicket(branch) else { continue }
            let name = branchTitle(branch)
            if let existing = found[ticket], existing != name { found[ticket] = .some(nil) }
            else { found[ticket] = name }
        }
    }
    return found.compactMapValues { $0 }
}

/// What a branch is about, readable: `CHE-1144/gmaps-analytics-api` →
/// "Gmaps analytics api". The ticket and any owner prefix are dropped; a
/// branch with nothing after its ticket keeps its full name.
public func branchTitle(_ branch: String) -> String {
    let after = branch.firstMatch(of: #/(?i)(?:^|/)[a-z]{2,10}-\d{1,6}[/_-]?/#)
        .map { String(branch[$0.range.upperBound...]) } ?? branch
    let slug = after.split(separator: "/").last.map(String.init) ?? after
    let words = slug.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
    guard let first = words.first else { return branch }
    return first.uppercased() + words.dropFirst()
}

/// The branch checked out in `dir`, read from `.git` without running git: a
/// directory in a clone, a `gitdir:` pointer file in a worktree.
public func checkedOutBranch(_ dir: String,
                             read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) -> String? {
    var gitDir = dir + "/.git"
    if let pointer = read(gitDir), pointer.hasPrefix("gitdir:") {
        gitDir = pointer.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let head = read(gitDir + "/HEAD"), head.hasPrefix("ref: refs/heads/") else { return nil }
    return head.dropFirst("ref: refs/heads/".count).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Unit separator: names and paths contain spaces and, in principle, tabs.
let fieldSeparator = "\u{1F}"

/// Parse `path␟name␟directory␟branch␟state` rows.
public func parseConductorWorkspaces(_ out: String) -> ConductorWorkspaces {
    var result = ConductorWorkspaces()
    for line in out.split(whereSeparator: \.isNewline) {
        let f = line.split(separator: Character(fieldSeparator), omittingEmptySubsequences: false).map(String.init)
        guard f.count == 5, !f[0].isEmpty else { continue }
        let (path, name, directory, branch, state) = (f[0], f[1], f[2], f[3], f[4])
        let archived = state == "archived"
        if !name.isEmpty { result.names[path] = name }
        if archived { result.archived.insert(path) }
        if let ticket = branchTicket(branch) {
            let label = name.isEmpty ? directory : name
            // a live workspace beats an archived one with the same ticket
            if !label.isEmpty, !archived || result.byTicket[ticket]?.archived != false {
                result.byTicket[ticket] = .init(name: label, archived: archived)
            }
        }
    }
    return result
}

/// `CHE-1341/marketing-send-links` or `pedro/che-1341-fix` → `che1341`.
public func branchTicket(_ branch: String) -> String? {
    let lower = branch.lowercased()
    guard let m = lower.firstMatch(of: #/(?:^|/)([a-z]{2,10})-(\d{1,6})(?:$|[^0-9])/#) else { return nil }
    return String(m.1) + String(m.2)
}

/// `che1341-pg` → (`che1341`, `pg`), `che1144` → (`che1144`, ``). The ticket
/// leads the name; the dash inside it is optional because Docker names can't
/// start a word with one the way branches do.
public func nameTicket(_ name: String) -> (ticket: String, rest: String)? {
    let lower = name.lowercased()
    guard let m = lower.prefixMatch(of: #/([a-z]{2,10})-?(\d{1,6})(?![0-9])[-_]?(.*)/#) else { return nil }
    return (String(m.1) + String(m.2), String(m.3))
}

/// The workspace a path sits in, and how far below it the path goes.
/// Longest match wins, so a workspace nested inside another still resolves.
public func conductorWorkspace(for cwd: String, names: [String: String]) -> (name: String, rest: [String])? {
    var best: (path: String, name: String)?
    for (path, name) in names where cwd == path || cwd.hasPrefix(path + "/") {
        if best == nil || path.count > best!.path.count { best = (path, name) }
    }
    guard let match = best else { return nil }
    let rest = cwd.dropFirst(match.path.count).split(separator: "/").map(String.init)
    return (match.name, rest)
}
