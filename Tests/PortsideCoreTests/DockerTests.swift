import Testing
@testable import PortsideCore

@Test func dockerPortMapping() {
    // shape of Docker's GET /containers/json, including the IPv4+IPv6 pair a
    // published port always comes in
    let json = """
    [{"Id":"4f1c9a","Names":["/it-journal-test"],"Image":"postgres:16-alpine","Ports":[
      {"IP":"0.0.0.0","PrivatePort":5432,"PublicPort":5599,"Type":"tcp"},
      {"IP":"::","PrivatePort":5432,"PublicPort":5599,"Type":"tcp"}]},
     {"Names":["/wa-gateway-app"],"Image":"golang:1.25","Ports":[
      {"IP":"0.0.0.0","PrivatePort":8080,"PublicPort":8080,"Type":"tcp"}]}]
    """
    let map = parseDockerContainers(fromJSON: json)
    #expect(map.count == 2)
    #expect(map[5599] == DockerContainer(id: "4f1c9a", name: "it-journal-test", image: "postgres:16-alpine"))
    #expect(map[8080] == DockerContainer(name: "wa-gateway-app", image: "golang:1.25"))
    // the container port itself is not a host port
    #expect(map[5432] == nil)
}

@Test func dockerIgnoresUnpublishedAndUDP() {
    let json = """
    [{"Names":["/internal-only"],"Image":"redis:7-alpine","Ports":[
      {"PrivatePort":6379,"Type":"tcp"}]},
     {"Names":["/udp-thing"],"Image":"x","Ports":[
      {"IP":"0.0.0.0","PrivatePort":53,"PublicPort":9999,"Type":"udp"}]}]
    """
    #expect(parseDockerContainers(fromJSON: json).isEmpty)
}

@Test func dockerToleratesGarbage() {
    // Docker down, curl failed, socket returned an error page — all must be
    // empty maps, never a crash, so rows just keep their process-level name
    #expect(parseDockerContainers(fromJSON: "").isEmpty)
    #expect(parseDockerContainers(fromJSON: "not json").isEmpty)
    #expect(parseDockerContainers(fromJSON: #"{"message":"page not found"}"#).isEmpty)
    #expect(parseDockerContainers(fromJSON: #"[{"Names":[],"Ports":[]}]"#).isEmpty)
}

@Test func containerRowsLeadWithTheWorkspaceNotTheDirectory() {
    // compose builds "chennai-postgres-1" out of the stack directory, a service
    // and a replica index, so a renamed workspace never appears in it
    let json = """
    [{"Names":["/chennai-postgres-1"],"Image":"postgres:16",
      "Labels":{"com.docker.compose.project":"chennai","com.docker.compose.service":"postgres",
                "com.docker.compose.project.working_dir":"/Users/pedro/conductor/workspaces/core/chennai"},
      "Ports":[{"IP":"0.0.0.0","PrivatePort":5432,"PublicPort":5544,"Type":"tcp"}]},
     {"Names":["/wa-gateway-postgres"],"Image":"postgres:16-alpine",
      "Labels":{"com.docker.compose.project":"wa-gateway","com.docker.compose.service":"postgres",
                "com.docker.compose.project.working_dir":"/tmp/wa-gateway"},
      "Ports":[{"IP":"0.0.0.0","PrivatePort":5432,"PublicPort":5433,"Type":"tcp"}]},
     {"Names":["/one-off-eval"],"Image":"postgres:16-alpine","Labels":{},
      "Ports":[{"IP":"0.0.0.0","PrivatePort":5432,"PublicPort":55433,"Type":"tcp"}]}]
    """
    let map = parseDockerContainers(fromJSON: json)
    var w = ConductorWorkspaces()
    w.names = ["/Users/pedro/conductor/workspaces/core/chennai": "GMaps link"]

    #expect(dockerRowName(map[5544]!, workspaces: w) == "GMaps link/postgres")
    // a stack outside any workspace still beats the container's own name
    #expect(dockerRowName(map[5433]!, workspaces: w) == "wa-gateway/postgres")
    // plain `docker run`, no compose labels: keep the container name
    #expect(dockerRowName(map[55433]!, workspaces: w) == "one-off-eval")
    // without Conductor the stack directory is the best available name
    #expect(dockerRowName(map[5544]!, workspaces: ConductorWorkspaces()) == "chennai/postgres")
}

@Test func containerDirectoryIsWhereTheStackLives() {
    func container(_ dir: String?) -> DockerContainer {
        DockerContainer(name: "c", image: "i", project: "p", service: "s", workingDir: dir)
    }
    #expect(containerDirectory(container("/Users/pedro/w/core/valencia")) == "/Users/pedro/w/core/valencia")
    // a stack kept in a dotfolder should open the checkout around it
    #expect(containerDirectory(container("/Users/pedro/w/core/port-louis/.context"))
            == "/Users/pedro/w/core/port-louis")
    // started with plain `docker run`: nowhere to open, so offer nothing
    #expect(containerDirectory(container(nil)) == nil)
    #expect(containerDirectory(container("")) == nil)
}

@Test func ticketNamedContainersShowTheirWorkspace() {
    var w = ConductorWorkspaces()
    w.byTicket = ["che1341": .init(name: "Better MKT attribution", archived: true),
                  "che500": .init(name: "lima", archived: false)]
    w.archived = ["/w/core/tripoli"]
    let run = DockerContainer(name: "che1341-pg", image: "postgres:16")
    // a bare ticket number says nothing; the workspace behind it does
    #expect(dockerRowName(run, workspaces: w) == "Better MKT attribution/pg")
    #expect(dockerOrphanReason(run, workspaces: w) != nil)
    let live = DockerContainer(name: "che500-redis", image: "redis")
    #expect(dockerRowName(live, workspaces: w) == "lima/redis")
    #expect(dockerOrphanReason(live, workspaces: w) == nil)
    // compose: the ticket is the project, the service names the container
    let stack = DockerContainer(name: "che500-postgres-1", image: "postgres", project: "che500",
                                service: "postgres", workingDir: "/w/core/elsewhere")
    #expect(dockerRowName(stack, workspaces: w) == "lima/postgres")
    // no ticket match: the stack's directory beats compose's project name
    let unknown = DockerContainer(name: "che1144-postgres-1", image: "postgres", project: "che1144",
                                  service: "postgres", workingDir: "/w/core/wellington-api-5b")
    #expect(dockerRowName(unknown, workspaces: w) == "wellington-api-5b/postgres")
    // an archived workspace by directory, even without a ticket
    let inArchived = DockerContainer(name: "x-db-1", image: "postgres", project: "x",
                                     service: "db", workingDir: "/w/core/tripoli/.context")
    #expect(dockerOrphanReason(inArchived, workspaces: w) != nil)
    // a gone compose directory alone isn't left over: the WhatsApp gateway lives like that
    let gone = DockerContainer(name: "wa", image: "postgres", project: "wa-gateway",
                               service: "postgres", workingDir: "/tmp/wa-gateway")
    #expect(dockerOrphanReason(gone, workspaces: w) == nil)
}

@Test func branchesSayWhatAStackIsFor() {
    #expect(branchTitle("CHE-1144/gmaps-analytics-api") == "Gmaps analytics api")
    #expect(branchTitle("pedro/che-77-fix_login") == "Fix login")
    #expect(branchTitle("CHE-9") == "CHE-9")
    // a worktree's .git is a pointer to where HEAD lives
    let files = ["/w/x/.git": "gitdir: /r/.git/worktrees/x\n",
                 "/r/.git/worktrees/x/HEAD": "ref: refs/heads/CHE-1144/gmaps-analytics-api\n",
                 "/c/.git/HEAD": "ref: refs/heads/main\n",
                 "/d/.git/HEAD": "0123abcd\n"]
    #expect(checkedOutBranch("/w/x", read: { files[$0] }) == "CHE-1144/gmaps-analytics-api")
    #expect(checkedOutBranch("/c", read: { files[$0] }) == "main")
    #expect(checkedOutBranch("/d", read: { files[$0] }) == nil)    // detached
    #expect(checkedOutBranch("/none", read: { files[$0] }) == nil)

    // a stack outside any workspace is named by its branch, ahead of the ticket
    var stack = DockerContainer(name: "che1144-postgres-1", image: "postgres", project: "che1144",
                                service: "postgres", workingDir: "/w/x")
    stack.branch = "CHE-1144/gmaps-analytics-api"
    #expect(dockerRowName(stack, workspaces: ConductorWorkspaces()) == "Gmaps analytics api/postgres")
    // a branch without a ticket (main) says nothing about the stack
    stack.branch = "main"
    #expect(dockerRowName(stack, workspaces: ConductorWorkspaces()) == "x/postgres")
}

@Test func dockerRunContainersBelongToTheSessionThatStartedThem() {
    let created = Date(timeIntervalSince1970: 1_797_000_000)
    func entry(_ offset: TimeInterval, cwd: String, _ command: String) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line: [String: Any] = ["timestamp": f.string(from: created.addingTimeInterval(offset)), "cwd": cwd,
                                   "message": ["content": [["type": "tool_use", "input": ["command": command]]]]]
        return String(data: try! JSONSerialization.data(withJSONObject: line), encoding: .utf8)!
    }
    let run = "docker run -d --name che1413-postgres -p 5413:5432 postgres:latest"
    let transcript = [
        entry(-0.2, cwd: "/w/core/bishkek", run),
        // a later mention of the same command is not the one that created it
        entry(3600, cwd: "/w/portside/bordeaux", run),
        // a different container whose name merely starts the same
        entry(-1, cwd: "/w/core/other", "docker run --name che1413-postgres-2 postgres"),
    ].joined(separator: "\n")
    #expect(creatorDirectory(transcript: transcript, name: "che1413-postgres", created: created)?.dir
            == "/w/core/bishkek")
    #expect(creatorDirectory(transcript: entry(3600, cwd: "/x", run), name: "che1413-postgres",
                             created: created) == nil)

    var w = ConductorWorkspaces()
    w.names = ["/w/core/bishkek": "Pago en efectivo toggle"]
    var c = DockerContainer(name: "che1413-postgres", image: "postgres:latest", created: created)
    c.creatorDir = "/w/core/bishkek/apps/api"
    #expect(dockerRowName(c, workspaces: w) == "Pago en efectivo toggle/postgres")
    #expect(containerDirectory(c) == "/w/core/bishkek/apps/api")
    w.archived = ["/w/core/bishkek"]
    #expect(dockerOrphanReason(c, workspaces: w) != nil)
}
