import XCTest
@testable import LocalServers

final class ScanTests: XCTestCase {
    func testClassifier() {
        let path = "/Users/me/Documents/repositories/project"
        for name in ["claude", "codex", "Cursor", "2.1.340", "Ollama", "Spotify"] {
            XCTAssertFalse(Scan.isDev(name, path))
        }
        for name in ["node", "python3", "next-server (v15)", "workerd", "ollama"] {
            XCTAssertTrue(Scan.isDev(name, path))
        }
        XCTAssertFalse(Scan.isDev("node", "/"))
    }

    func testAttribution() {
        let tree: Scan.Tree = [7:(6,"node"), 6:(5,"zsh"), 5:(4,"codex"), 4:(1,"Cursor")]
        XCTAssertEqual(Scan.origin(7,tree),"Codex")
        XCTAssertNil(Scan.origin(7,[7:(6,"node"), 6:(7,"sh")]))
        XCTAssertNil(Scan.origin(7,[:]))
        XCTAssertEqual(Scan.origin(7,[7:(6,"node"),6:(1,"claude")]),"Claude")
    }

    func testLogos() {
        for name in ["claude", "cursor", "codex", "docker"] {
            XCTAssertTrue(AppLogo.images[name]?.isValid == true, name)
        }
        XCTAssertEqual(Scan.origin(7, [7:(6,"node"), 6:(1,"com.docker.backend")]), "Docker")
        XCTAssertFalse(Scan.isDocker("dockerfile-language-server"))
    }

    func testProjects() {
        XCTAssertEqual(Scan.project("/code/foo/.claude/worktrees/test"),"foo / test")
        XCTAssertEqual(Scan.project("/home/u/.codex/worktrees/bar/foo"),"foo / bar")
        XCTAssertEqual(Scan.project("/code/foo/packages/web"),"foo / web")
        XCTAssertNil(Scan.project("/"))
    }

    func testUsage() {
        let old = Usage(start: 1, time: 4, cpu: 1, energy: 900, memory: 0)
        let new = Usage(start: 1, time: 6, cpu: 2, energy: 200000900, memory: 0)
        XCTAssertEqual(new.rates(since: old).0, 50)
        XCTAssertEqual(new.rates(since: old).1, 100)
        XCTAssertNil(new.rates(since: nil).1)
        XCTAssertNil(new.rates(since: Usage(start: 2,time: 4,cpu: 1,energy: 9,memory: 0)).0)
    }

    func testFields() {
        XCTAssertEqual(Scan.fields(["p15","f1","n*:3000","f2","n[::1]:3000","p16","n/tmp/a b"]),
                       [15:["*:3000","[::1]:3000"],16:["/tmp/a b"]])
    }

    func testStopRequiresSameVerifiedListener() {
        func listener(start: UInt64? = 10, ports: [Int] = [3000], dev: Bool = true, pid: Int32 = 2345) -> Server {
            Server(pid: pid, ports: ports, name: "test", path: "/test", executable: "node",
                   origin: nil, dev: dev, usage: start.map {
                       Usage(start: $0, time: 12, cpu: 1, energy: nil, memory: 0)
                   })
        }
        let target = listener()
        XCTAssertTrue(target.matchesTarget(listener()))
        XCTAssertFalse(target.matchesTarget(listener(start: 11)))
        XCTAssertFalse(target.matchesTarget(listener(start: nil)))
        XCTAssertFalse(target.matchesTarget(listener(ports: [3000, 3001])))
        XCTAssertFalse(target.matchesTarget(listener(dev: false)))
        XCTAssertFalse(target.matchesTarget(listener(pid: 2346)))
        XCTAssertFalse(listener(pid: -1).canStop)
        XCTAssertFalse(listener(pid: 0).canStop)
        XCTAssertFalse(listener(start: nil).canStop)
    }
}

final class ConnectionTests: XCTestCase {
    func testMatchBothEndsAcrossPorts() {
        let connections = Connections([
            "p100","cnode","n[::1]:3000->[::1]:51000","n[::1]:3000->[::1]:51001",
            "n127.0.0.1:3001->127.0.0.1:51002","n127.0.0.1:3001->127.0.0.1:51002",
            "n127.0.0.1:51003->127.0.0.1:3000",
            "p200","cCodex (Aperitif)","n[::1]:51000->[::1]:3000","n[::1]:51001->[::1]:3000",
            "p300","cGoogle Chrome Helper (Aperitif)","n127.0.0.1:51002->127.0.0.1:3001"
        ])
        XCTAssertEqual(connections.clients(pid: 100, ports: [3000,3001]), ["Codex":2,"Chrome":1])
        XCTAssertEqual(connections.clients(pid: 100, ports: [3000]), ["Codex":2])
        XCTAssertEqual(connections.clients(pid: 200, ports: [3000]), [:])
    }

    func testNoGuessForMissingPeer() {
        let connections = Connections(["p1","n[::1]:3000->[::1]:54321",
            "p2","cClaude Helper","n127.0.0.1:54321->127.0.0.1:3000"])
        XCTAssertEqual(connections.clients(pid: 1, ports: [3000]), ["Unknown":1])
    }
}

final class HygieneTests: XCTestCase {
    private func server(_ name: String, pid: Int32, gb: Double = 0.1, hours: Double = 1, checkout: Bool = true, exe: String = "node") -> Server {
        Server(pid: pid, ports: [3000 + Int(pid)], name: name, path: "/x", executable: exe, origin: nil, dev: true,
               usage: Usage(start: 1, time: 1, cpu: 0, energy: nil, memory: UInt64(gb * Double(1 << 30))),
               checkout: checkout, started: Date(timeIntervalSinceNow: -hours * 3600))
    }

    @MainActor func testProjectCollapse() {
        let model = Monitor()
        let a = server("studio / web", pid: 7)
        let b = server("studio / api", pid: 8)
        func rows(_ items: [Server], checkouts: Int? = nil) -> [Server] {
            Panel.ProjectGroup(repo: "studio", items: items, checkouts: checkouts,
                               collapsed: model.collapsedRepos.contains("studio")).rows
        }
        model.servers = [a, b]
        model.pendingStop = a
        XCTAssertEqual(rows([a,b]).count, 2)
        model.toggleRepo("other")
        XCTAssertEqual(model.pendingStop?.id, a.id)
        model.toggleRepo("studio")
        XCTAssertNil(model.pendingStop)
        model.servers = [b, a]
        XCTAssertTrue(rows([b,a]).isEmpty)
        XCTAssertEqual(rows([a]).first?.id, a.id)
        XCTAssertTrue(rows([a], checkouts: 2).isEmpty)
        model.toggleRepo("studio")
        XCTAssertEqual(rows([b,a]).count, 2)
        XCTAssertTrue(model.collapsedRepos.contains("other"))
    }

    func testLevels() {
        XCTAssertEqual(server("a", pid: 1, gb: 1).level, .ok)
        XCTAssertEqual(server("a", pid: 1, gb: 2.5).level, .warn)
        XCTAssertEqual(server("a", pid: 1, gb: 7).level, .critical)
        XCTAssertEqual(server("a", pid: 1, hours: 30).level, .warn)
    }

    func testSeverityMatchesLevel() {
        XCTAssertEqual(Hygiene.severity([server("a", pid: 1, gb: 1)]), 0.125, accuracy: 0.001)
        XCTAssertEqual(Hygiene.severity([server("a", pid: 1, gb: 4)]), 0.5, accuracy: 0.001)
        XCTAssertEqual(Hygiene.severity([server("a", pid: 1, gb: 0.1, hours: 30)]), 0.4, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(Hygiene.severity([server("a", pid: 1, gb: 7)]), 0.8)
        XCTAssertEqual(Hygiene.severity([]), 0)
    }

    func testDuplicatesCountCheckoutsNotPackages() {
        let monorepo = (1...5).map { server("mono / pkg\($0)", pid: Int32($0), checkout: false) }
        XCTAssertTrue(Hygiene.duplicates(monorepo).isEmpty)
        let worktrees = [server("site", pid: 10), server("site / a", pid: 11), server("site / b", pid: 12)]
        XCTAssertEqual(Hygiene.duplicates(worktrees)["site"]?.count, 3)
        XCTAssertEqual(Hygiene.level(worktrees), .warn)
        XCTAssertEqual(Hygiene.flagged(worktrees).count, 3)
        let oneCheckoutManyProcesses = [server("site", pid: 20), server("site", pid: 21), server("site", pid: 22)]
        XCTAssertTrue(Hygiene.duplicates(oneCheckoutManyProcesses).isEmpty)
        XCTAssertEqual(server("ollama", pid: 30, gb: 8, hours: 99, exe: "ollama").level, .ok)
        XCTAssertEqual(Scan.projectInfo("/code/foo/packages/web")?.package, true)
        XCTAssertEqual(Scan.projectInfo("/code/foo/.claude/worktrees/a")?.package, false)
    }
}

final class ClaudeSessionTests: XCTestCase {
    func testSessionIdentityAndStatus() {
        let data = ClaudeSession.Metadata(pid: 42, procStart: "Thu Jan  1 00:00:00 1970",
            kind: "interactive", entrypoint: "cli", cwd: NSHomeDirectory(), status: "idle", version: "2.1.340")
        let start = Date(timeIntervalSince1970: 0.9)
        let session = ClaudeSession.validated(data, pid: 42, command: "2.1.340", started: start, bytes: 42)
        XCTAssertEqual(session?.status, "Idle")
        XCTAssertEqual(session?.project, "~")
        XCTAssertEqual(session?.source, "Terminal")
        XCTAssertEqual(session?.bytes, 42)
        XCTAssertNil(ClaudeSession.validated(data, pid: 42, command: "claude",
            started: start.addingTimeInterval(1), bytes: nil))
        XCTAssertNil(ClaudeSession.validated(data, pid: 43, command: "claude", started: start, bytes: nil))
        XCTAssertNil(ClaudeSession.validated(data, pid: 42, command: "node", started: start, bytes: nil))
    }

    func testDesktopWorktree() {
        let data = ClaudeSession.Metadata(pid: 43, procStart: "Thu Jan  1 00:00:00 1970",
            kind: "interactive", entrypoint: "claude-desktop", cwd: "/projects/demo/.claude/worktrees/preview",
            status: "busy", version: nil)
        let session = ClaudeSession.validated(data, pid: 43, command: "claude",
            started: Date(timeIntervalSince1970: 0), bytes: nil)
        XCTAssertEqual(session?.source, "Desktop")
        XCTAssertEqual(session?.project, "demo / preview")
        XCTAssertEqual(session?.status, "Working")
        XCTAssertNil(session?.bytes)
    }
}

final class ClaudeChatTests: XCTestCase {
    func testStopRequiresSameSavedIdleConversation() {
        let id = UUID()
        func session(_ state: String = "Idle", _ uuid: UUID? = nil, saved: Bool = true) -> ClaudeSession {
            ClaudeSession(pid: 88, started: Date(timeIntervalSince1970: 42), project: "demo",
                          source: "Terminal", status: state, bytes: nil,
                          chat: ClaudeChat(id: uuid ?? id, cwd: "/tmp", source: "Terminal"), saved: saved)
        }
        XCTAssertTrue(session().matchesIdle(session()))
        XCTAssertFalse(session().matchesIdle(session("Working")))
        XCTAssertFalse(session("Working").matchesIdle(session()))
        XCTAssertFalse(session().matchesIdle(session("Idle", UUID())))
        XCTAssertFalse(session().matchesIdle(session(saved: false)))
        XCTAssertFalse(session().matchesIdle(session("Unknown")))
    }

    func testHistoryAndResumeReference() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cwd = root.appendingPathComponent("Sam's repo")
        try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let chat = ClaudeChat(id: UUID(), cwd: cwd.path, source: "Desktop")
        let folder = root.appendingPathComponent(cwd.path.replacingOccurrences(
            of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(chat.uuid + ".jsonl")
        XCTAssertFalse(chat.hasHistory(in: root))
        try Data().write(to: file)
        XCTAssertFalse(chat.hasHistory(in: root))
        try Data("{\"type\":\"user\"}\n".utf8).write(to: file)
        XCTAssertTrue(chat.hasHistory(in: root))
        XCTAssertTrue(chat.resumeCommand.contains("Sam'\\''s repo"))
        XCTAssertTrue(chat.resumeCommand.hasSuffix("--resume " + chat.uuid))
        XCTAssertEqual(try JSONDecoder().decode(ClaudeChat.self, from: JSONEncoder().encode(chat)), chat)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: cwd)
        XCTAssertFalse(chat.hasHistory(in: root))
    }
}
