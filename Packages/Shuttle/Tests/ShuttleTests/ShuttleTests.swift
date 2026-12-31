// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import Shuttle

// Byte-level checks against the Rust side's own tests (core/night-proto), so the two stay in step.

@Test func frameLayoutMatchesRust() throws {
    var f = Wire.frame(.input, channel: 7, Data("ls\n".utf8))
    #expect(Array(f) == [3, 0, 0, 0, 1, 7, 0, 0, 0, 0x6c, 0x73, 0x0a])
    let frame = try #require(try Wire.takeFrame(&f))
    #expect(frame.channel == 7 && frame.payload == Data("ls\n".utf8) && f.isEmpty)
}

@Test func oversizedFrameIsRejected() {
    var f = Data([0x01, 0x00, 0x10, 0x00, 0, 0, 0, 0, 0])  // len = 1 MiB + 1
    #expect(throws: Wire.DecodeError.tooLarge((1 << 20) + 1)) { try Wire.takeFrame(&f) }
}

@Test func controlJSONMatchesSerde() throws {
    let frame = ClientMsg.resize(id: 3, cols: 80, rows: 24).frame
    let json = try JSONSerialization.jsonObject(with: frame.dropFirst(Wire.header)) as? [String: Any]
    #expect(json?["type"] as? String == "resize" && json?["cols"] as? Int == 80)
    #expect(DaemonMsg(json: Data(#"{"type":"opened","id":4}"#.utf8)) == .opened(id: 4))
}

@Test func gridAppliesAPartialScreen() {
    // cols 2, rows 3, cursor (1,2), visible, 1 line: row 2 = "é" (bold, rgb fg) + blank
    var p = Data([2, 0, 3, 0, 1, 0, 2, 0, 1, 0, 1, 0, 2, 0])
    p += Data([0xE9, 0, 0, 0, 1, 2, 3, 4, 0, 0]) + Data([0x12, 0])  // fgRGB | bgIndexed | bold
    p += Data(repeating: 0, count: 12)
    var g = Grid()
    let applied = g.apply(p)
    #expect(applied)
    #expect(g.cols == 2 && g.rows == 3 && g.cursor == (1, 2) && g.cursorVisible)
    #expect(g.cells[4].ch == 0xE9 && g.cells[4].flags == 0x12 && g.cells[4].fg == (1, 2, 3))
    let truncated = g.apply(p.dropLast())
    #expect(!truncated)
    // 65535 × 65535 with no lines: must be refused, not allocated.
    var huge = Grid()
    let refused = huge.apply(Data([0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 1, 0, 0, 0]))
    #expect(!refused && huge.cols == 0)
}

/// The real thing: Swift client ↔ Rust daemon on a temp socket. Skipped if nightd hasn't been built.
@Test func talksToARealDaemon() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/nightd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p nightd` first")
    let dir = FileManager.default.temporaryDirectory.appending(path: "shuttle-\(getpid())")
    let socket = dir.appending(path: "nightd.sock").path
    defer { try? FileManager.default.removeItem(at: dir) }

    let conn = try DaemonLauncher.connect(socket: socket, helper: helper)
    defer { DaemonLauncher.stop(pid: conn.daemonPID) }

    let state = Mutex(Grid(), [DaemonMsg]())
    conn.start(onFrame: { f in
        state.update { grid, msgs in
            if f.kind == Wire.Kind.screen.rawValue { grid.apply(f.payload) }
            else if let m = DaemonMsg(json: f.payload) { msgs.append(m) }
        }
    }, onClose: {})
    conn.send(.open(program: "/bin/sh", cwd: "/tmp", cols: 80, rows: 24))
    let id = try #require(wait { state.read { $1.compactMap { if case let .opened(id) = $0 { id } else { nil } }.first } })
    conn.input(Data("printf 'nightkite-%s\\n' swift\n".utf8), to: id)
    let seen = wait { state.read { g, _ in (0..<g.rows).contains { g.text(row: $0).contains("nightkite-swift") } ? true : nil } }
    #expect(seen == true)
}

private func wait<T>(_ secs: Double = 10, _ probe: () -> T?) -> T? {
    let end = Date().addingTimeInterval(secs)
    while Date() < end { if let v = probe() { return v }; usleep(20_000) }
    return nil
}

private final class Mutex: @unchecked Sendable {
    private let lock = NSLock()
    private var grid: Grid
    private var msgs: [DaemonMsg]
    init(_ g: Grid, _ m: [DaemonMsg]) { grid = g; msgs = m }
    func update(_ f: (inout Grid, inout [DaemonMsg]) -> Void) { lock.lock(); f(&grid, &msgs); lock.unlock() }
    func read<T>(_ f: (Grid, [DaemonMsg]) -> T) -> T { lock.lock(); defer { lock.unlock() }; return f(grid, msgs) }
}

/// Keystroke → echoed screen frame, socket only (no UI): the daemon's share of the §3 latency budget.
@Test func echoRoundTripIsFast() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/nightd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p nightd` first")
    let dir = FileManager.default.temporaryDirectory.appending(path: "shuttle-echo-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let conn = try DaemonLauncher.connect(socket: dir.appending(path: "nightd.sock").path, helper: helper)
    defer { DaemonLauncher.stop(pid: conn.daemonPID) }

    let frames = Mutex(Grid(), [DaemonMsg]())
    let arrived = NSCondition()
    nonisolated(unsafe) var count = 0
    conn.start(onFrame: { f in
        frames.update { _, msgs in if let m = DaemonMsg(json: f.payload), f.kind == 0 { msgs.append(m) } }
        if f.kind == Wire.Kind.screen.rawValue { arrived.lock(); count += 1; arrived.signal(); arrived.unlock() }
    }, onClose: {})
    conn.send(.open(program: "/bin/cat", cwd: "/tmp", cols: 80, rows: 24))
    let id = try #require(wait { frames.read { $1.compactMap { if case let .opened(id) = $0 { id } else { nil } }.first } })
    usleep(300_000)

    var ms: [Double] = []
    for _ in 0..<50 {
        arrived.lock(); let before = count; arrived.unlock()
        let t = DispatchTime.now().uptimeNanoseconds
        conn.input(Data("x".utf8), to: id)
        arrived.lock()
        while count == before { if !arrived.wait(until: Date().addingTimeInterval(1)) { break } }
        arrived.unlock()
        ms.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        usleep(20_000)
    }
    let p50 = ms.sorted()[ms.count / 2]
    print("echo round trip p50 \(p50) ms, max \(ms.max()!) ms")
    #expect(p50 < 3)
}

/// Folders and sessions end to end: replies pair with requests by `req`, models decode from the daemon's JSON.
@Test func sessionsOverTheWire() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/nightd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p nightd` first")
    let dir = FileManager.default.temporaryDirectory.appending(path: "shuttle-sessions-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let conn = try DaemonLauncher.connect(socket: dir.appending(path: "nightd.sock").path, helper: helper)
    defer { DaemonLauncher.stop(pid: conn.daemonPID) }

    let replies = Mutex(Grid(), [DaemonMsg]())
    nonisolated(unsafe) var byReq: [UInt32: DaemonMsg] = [:]
    let lock = NSLock()
    conn.start(onFrame: { f in
        guard f.kind == Wire.Kind.control.rawValue, let r = Reply(json: f.payload) else { return }
        if let req = r.req { lock.lock(); byReq[req] = r.msg; lock.unlock() } else { replies.update { _, m in m.append(r.msg) } }
    }, onClose: {})
    func ask(_ req: UInt32, _ msg: ClientMsg) -> DaemonMsg? {
        conn.send(msg.frame(req: req))
        return wait { lock.lock(); defer { lock.unlock() }; return byReq[req] }
    }

    guard case .state = ask(1, .subscribe) else { Issue.record("no state"); return }
    guard case let .folderChanged(folder) = ask(2, .addFolder(path: dir.path)) else { Issue.record("no folder"); return }
    #expect(folder.name == dir.lastPathComponent)
    guard case let .sessionChanged(s) = ask(3, .newSession(folder: folder.id, agent: .shell, cols: 80, rows: 24)) else { Issue.record("no session"); return }
    #expect(s.agent == .shell && s.terminal != nil && s.title == "Shell")
    guard case .error = ask(4, .newSession(folder: 999, agent: .shell, cols: 80, rows: 24)) else { Issue.record("expected an error"); return }
    // The subscriber also heard about the session as an event.
    let heard = wait { replies.read { _, m in m.contains { if case let .sessionChanged(x) = $0 { x.id == s.id } else { false } } ? true : nil } }
    #expect(heard == true)
    // Watching the folder sends its files as an event (the socket's own files are there).
    guard case .done = ask(5, .watchFiles(folder: folder.id)) else { Issue.record("watch failed"); return }
    let files = wait { replies.read { _, m in m.lazy.compactMap { if case let .files(f, _, list, _) = $0, f == folder.id { list } else { nil } }.first } }
    #expect(files?.contains { $0.path == "nightd.sock" && !$0.dir } == true)
}

@Test func fileTreeOrdersFoldersFirstAndOpensOnlyExpanded() {
    let tree = FileTree([FileEntry(path: "b.txt"), FileEntry(path: "src", dir: true), FileEntry(path: "src/z.rs"),
                         FileEntry(path: "src/a", dir: true), FileEntry(path: "src/a/x.rs", status: "M"), FileEntry(path: "A.md")])
    #expect(tree.rows(expanded: []).map(\.name) == ["src", "A.md", "b.txt"])
    let open = tree.rows(expanded: ["src", "src/a"])
    #expect(open.map(\.name) == ["src", "a", "x.rs", "z.rs", "A.md", "b.txt"])
    #expect(open.map(\.depth) == [0, 1, 2, 1, 0, 0])
    #expect(FileTree.ancestors(of: "src/a/x.rs") == ["src/a", "src"])
}

@Test func chatItemsDecodeAsTheDaemonSendsThem() throws {
    let json = #"{"type":"chat","session":"s1","reset":true,"items":[{"id":1,"kind":"user","text":"hi"},{"id":2,"kind":"tool","tool":"Edit","arg":"a.rs","diff":["-x","+y"],"added":1,"removed":1},{"id":3,"kind":"ask","request":"r1","tool":"Bash","title":"Allow?","arg":"ls","allowed":true},{"id":4,"kind":"sparkle"},{"id":5,"kind":"tool","tool":"Bash","arg":"make","result":"ok","note":"Build it","output":["ok"],"at":1000,"took":2500},{"id":6,"kind":"plan","todos":[{"text":"Find it","state":"inProgress"}]}]}"#
    let m = try #require(DaemonMsg(json: Data(json.utf8)))
    #expect(m == .chat(session: "s1", items: [
        ChatItem(id: 1, kind: .user("hi")),
        ChatItem(id: 2, kind: .tool(.init(tool: "Edit", arg: "a.rs", diff: ["-x", "+y"], added: 1, removed: 1))),
        ChatItem(id: 3, kind: .ask(request: "r1", tool: "Bash", title: "Allow?", arg: "ls", allowed: true)),
        ChatItem(id: 4, kind: .meta("")),
        ChatItem(id: 5, kind: .tool(.init(tool: "Bash", arg: "make", result: "ok", note: "Build it", output: ["ok"], at: 1000, took: 2500))),
        ChatItem(id: 6, kind: .plan([.init(text: "Find it", state: .inProgress)])),
    ], reset: true))
    let s = try JSONDecoder().decode(Session.self, from: Data(#"{"id":"a","folder":1,"agent":"claude","title":"t","state":"idle","created":1,"active":2}"#.utf8))
    #expect(!s.chat && !s.archived && s.detail.isEmpty)
}

@Test func limitsDecodeAsNightdSendsThem() throws {
    let json = #"{"type":"limits","limits":[{"window":"five_hour","used":21.0,"resetsAt":1796762400}],"updated":1796760677}"#
    let msg = try #require(DaemonMsg(json: Data(json.utf8)))
    guard case let .limits(l, updated) = msg else { Issue.record("not limits: \(msg)"); return }
    #expect(updated == 1796760677)
    #expect(l == [Limit(window: "five_hour", used: 21, resetsAt: Date(timeIntervalSince1970: 1796762400))])
    #expect(l[0].used(at: Date(timeIntervalSince1970: 1796762399)) == 21)
    #expect(l[0].used(at: Date(timeIntervalSince1970: 1796762400)) == 0)
}

@Test func relayMessagesMatchNightd() throws {
    let json = #"{"type":"relay","connect":true,"answer":false,"port":7347,"devices":[{"name":"Phone","key":"ab","added":5,"online":true}]}"#
    #expect(DaemonMsg(json: Data(json.utf8)) == .relay(connect: true, answer: false, port: 7347, devices: [RelayDevice(name: "Phone", key: "ab", added: 5, online: true)]))
    #expect(DaemonMsg(json: Data(#"{"type":"relay","connect":false,"answer":false,"port":null,"devices":[]}"#.utf8)) == .relay(connect: false, answer: false, port: nil, devices: []))
    #expect(DaemonMsg(json: Data(#"{"type":"relay","connect":true,"answer":false,"port":1,"devices":[],"pairing":"0420"}"#.utf8)) == .relay(connect: true, answer: false, port: 1, devices: [], pairing: "0420"))
    let far = #"{"type":"relay","connect":true,"answer":false,"port":null,"devices":[],"server":"t@r:1","reached":false,"problem":"token"}"#
    #expect(DaemonMsg(json: Data(far.utf8)) == .relay(connect: true, answer: false, port: nil, devices: [], server: "t@r:1", problem: "token"))
    #expect(DaemonMsg(json: Data(#"{"type":"relayPairing","name":"Phone","digits":"0472"}"#.utf8)) == .relayPairing(name: "Phone", digits: "0472"))
    let body = ClientMsg.relaySet(answer: true).frame.dropFirst(Wire.header)
    #expect(String(decoding: body, as: UTF8.self) == #"{"answer":true,"connect":null,"server":null,"type":"relaySet"}"#)
}

@Test func aRunOfStepsReadsAsALine() {
    let t = { (tool: String, arg: String, at: UInt64, took: UInt32) in ChatItem.Tool(tool: tool, arg: arg, result: "", at: at, took: took) }
    let run = [t("Bash", "cargo test", 1_000, 2_000), t("Read", "src/a.rs", 4_000, 100), t("Bash", "make", 5_000, 1_000), t("Grep", "foo", 70_000, 3_000)]
    #expect(Block.summary(run) == "Ran 2 commands, read a file, searched")
    #expect(Block.duration(run) == "1m 12s")
    let asking = ChatItem.Tool(tool: "Bash", arg: "make")
    #expect(Block.summary([asking]) == "A command", "not run yet: it may be waiting for you to allow it")
    #expect(Block.summary([t("Read", "a", 0, 0), asking]) == "Read a file")
    #expect(Block.summary([asking, asking, ChatItem.Tool(tool: "Read", arg: "a")]) == "2 commands, a file", "cut off before any finished")
    #expect(Block.summary([t("Edit", "/x/Main.swift", 0, 0)]) == "Edited Main.swift")
    #expect(Block.duration([t("Read", "a", 0, 0)]) == nil, "a conversation read back has no times")
    #expect(Block.duration([ChatItem.Tool(tool: "Bash", arg: "make", at: 1_000)]) == nil, "a run still going has no total yet")
    #expect(Block.doing(ChatItem.Tool(tool: "Bash", arg: "make", note: "Build the app")) == "Build the app")
    #expect(Block.doing(ChatItem.Tool(tool: "Read", arg: "/x/a.rs")) == "Reading a.rs")
    let plan = { (s: ChatItem.Todo.State) in ChatItem(id: 9, kind: .plan([.init(text: "a", state: .completed), .init(text: "b", state: s)])) }
    #expect(Block.plan([plan(.inProgress)])?.count == 2)
    #expect(Block.plan([plan(.completed)]) == nil, "a finished plan isn't pinned")
    #expect(Block.plan([plan(.completed)], working: true)?.count == 2, "until the turn that finished it ends")
    #expect(Block.from([plan(.inProgress)]).isEmpty, "and it isn't in the conversation")
}

@Test func whenAMessageWasSentReadsAsPeopleSayIt() {
    let now = Date(timeIntervalSince1970: 1_797_500_000)
    let ago = { (s: Double) in UInt64((now.timeIntervalSince1970 - s) * 1000) }
    #expect(Block.when(0, now: now) == nil, "not known")
    #expect(Block.when(ago(20), now: now) == "Just now")
    #expect(Block.when(ago(54 * 60), now: now) == "54 minutes ago")
    #expect(Block.when(ago(60), now: now) == "1 minute ago")
    #expect(Block.when(ago(26 * 3600), now: now)?.hasPrefix("Yesterday at") == true)
}

@Test func whatAnAgentOffersAndTheNewItemsDecodeAndRead() throws {
    let json = #"{"type":"chatInfo","session":"s1","info":{"models":[{"id":"opus","name":"Opus 5.5","detail":"Best"}],"model":"opus","efforts":[{"id":"high","name":"High"}],"modes":[{"id":"default","name":"Ask before edits"}],"mode":"default","commands":[{"name":"compact","hint":"[instructions]"},{"name":"review"},{"name":"code-review"}],"context":{"used":53000,"max":1000000,"parts":[{"name":"Messages","tokens":9000}]},"images":true}}"#
    guard case let .chatInfo(session, info)? = DaemonMsg(json: Data(json.utf8)) else { Issue.record("not chatInfo"); return }
    #expect(session == "s1" && info.model == "opus" && info.models[0].detail == "Best" && info.images)
    #expect(info.context?.fraction == 0.053 && Block.tokens(53000) == "53k" && Block.tokens(1_000_000) == "1M" && Block.tokens(9500) == "9.5k")
    #expect(Block.commands(info.commands, matching: "rev").map(\.name) == ["review", "code-review"], "prefix matches first")
    let items = #"{"type":"chat","session":"s1","reset":true,"items":[{"id":1,"kind":"user","text":"look","images":["AAA"]},{"id":2,"kind":"thinking","text":"hm","took":4000},{"id":3,"kind":"text","text":"Fixed."},{"id":4,"kind":"meta","text":"Worked for 7s · Opus 5.5"},{"id":5,"kind":"ask","request":"r","tool":"Bash","title":"t","arg":"ls","allowed":true},{"id":6,"kind":"error","text":"Overloaded"}]}"#
    guard case let .chat(_, list, _)? = DaemonMsg(json: Data(items.utf8)) else { Issue.record("not chat"); return }
    #expect(Block.from(list).map(\.kind) == [
        .user("look", sent: 0, images: ["AAA"]), .thinking("hm", took: 4000), .text("Fixed."),
        .footer("Worked for 7s · Opus 5.5", reply: "Fixed."), .answered(allowed: true, what: "ls"), .error("Overloaded"),
    ])
}

@Test func streamedWordsAreAddedOnlyWhereTheyFollow() {
    var chat = [ChatItem(id: 1, kind: .text("Héllo")), ChatItem(id: 2, kind: .thinking("a", took: 0))]
    chat.add(" there", to: 1, at: 6)  // bytes, as the daemon counts
    chat.add("b", to: 2, at: 1)
    chat.add("again", to: 1, at: 6)  // late: it has more already
    chat.add("x", to: 9, at: 0)
    #expect(chat.map(\.kind) == [.text("Héllo there"), .thinking("ab", took: 0)])
}

@Test func diffLinesAreNumberedFromTheirHunk() {
    let lines = DiffLine.parse(["@@ -10,3 +12,4 @@ def x", " keep", "-gone", "\\ No newline at end of file", "+new", " tail", "@@ -, + @@", "+x", "Binary files a and b differ"])
    #expect(lines.map { "\($0.sign)\($0.number)" } == ["@0", " 12", "-11", "@0", "+13", " 14", "@0", "+0", "@0"])
    #expect(lines[2].text == "gone" && lines[3].text.hasPrefix("\\") && lines[8].text == "Binary files a and b differ")
}

@Test func asksAndModesReadTheSameOnBothApps() {
    #expect(askWords(tool: "Bash", arg: "ls", folder: "api") == ("A command in api", "$ ls"))
    #expect(askWords(tool: "Bash", arg: "", folder: nil) == ("A command in this folder", ""), "no lone $")
    #expect(ChatChoice.symbol("default", "Ask before edits") == "hand.raised.fill")
    #expect(ChatChoice.symbol("acceptEdits", "Accept edits") == "square.and.pencil")
    #expect(Block.inFolder("/a/b/c.swift", "/a/b") == "c.swift" && Block.inFolder("/a/bc.swift", "/a/b") == "/a/bc.swift")
}

/// "c:b" is commit c with parent b; "@name" makes a branch point at it.
private func graph(_ lines: String...) -> CommitGraph {
    CommitGraph(lines.map { line in
        let words = line.split(separator: " ").map(String.init), own = words[0].split(separator: ":").map(String.init)
        return Commit(hash: own[0], parents: own.count > 1 ? own[1].split(separator: ",").map(String.init) : [], refs: words.dropFirst().map { GitRef(name: String($0.dropFirst()), kind: .branch) })
    })
}

@Test func graphKeepsMainInTheFirstLane() {
    // Two branches ahead of main, a merge below, then the start.
    let g = graph("s:r @side", "t:x @other", "r:m", "m:x,b @main", "b:a", "x:a", "a")
    #expect(g.lanes == [1, 2, 1, 0, 1, 0, 0])
    #expect(g.width == 3)
    // The merge's second line runs down the lane its branch has, and that branch comes back to the first.
    #expect(g.edges.contains(.init(child: 3, parent: 4, from: 0, run: 1, to: 1, merged: true, color: 3)))
    #expect(g.edges.contains(.init(child: 4, parent: 6, from: 1, run: 1, to: 0, merged: false, color: 3)))
    // "other" left main below the merge: its line crosses the rows between.
    #expect(g.crossing[4].contains { g.edges[$0].child == 1 })
    #expect(g.brought(by: 3).rows == [4] && g.brought(by: 3).whole)
    #expect(g.brought(by: 0).rows.isEmpty)
}

@Test func graphColoursBranches() {
    let g = graph("s:r @side", "t:x @other", "r:m", "m:x,b @main", "b:a", "x:a", "a")
    #expect(g.colors == [1, 2, 1, 0, 3, 0, 0])  // a branch keeps its colour, and main's is its own
    #expect(g.edges.map(\.color) == [1, 2, 1, 0, 3, 3, 0])  // a merge's second line is the colour of what it brought in
}

@Test func graphHandlesOctopusesDetachedHeadsAndOlderParents() {
    let g = graph("o:a,b,c", "a:z", "b:z", "c:y")
    #expect(g.brought(by: 0).rows == [2, 3] && !g.brought(by: 0).whole)  // c's parent is older than the list
    #expect(g.edges.filter { $0.parent == nil }.count == 3)
    #expect(Set(g.lanes).count == 3)
    // Only a remote's own main is the main branch, not whatever ends in "/main".
    let named = CommitGraph([Commit(hash: "x", refs: [.init(name: "origin/release/main", kind: .remote)]), Commit(hash: "y", refs: [.init(name: "origin/main", kind: .remote)])])
    #expect(named.lanes == [1, 0])
    #expect(graph().width == 0 && graph("only").lanes == [0])
}

@Test func commitsKnowTheirPageOnGitHub() {
    func page(_ s: String) -> String? { Commit(hash: "abc", subject: s).page(on: "https://github.com/o/r")?.absoluteString }
    #expect(page("Merge pull request #12 from o/side") == "https://github.com/o/r/pull/12")
    #expect(page("fix: a thing (#7) (#34)") == "https://github.com/o/r/pull/34")
    for s in ["Fix it", "Revert \"fix: a thing (#7)\"", "See #12", "Merge branch 'side'", ""] { #expect(page(s) == "https://github.com/o/r/commit/abc") }
}

@Test func historyMessagesDecode() {
    let log = #"{"type":"logged","folder":1,"tips":"t","more":false,"github":"https://github.com/o/r","commits":[{"hash":"abcdef0123","parents":["1"],"subject":"Hi","author":"me","at":5,"refs":[{"name":"main","kind":"branch","head":true},{"name":"v1","kind":"tag"}]},{"hash":"1","parents":[],"subject":"","author":"","at":0}]}"#
    guard case let .logged(1, "t", commits?, false, "https://github.com/o/r", nil) = DaemonMsg(json: Data(log.utf8)) else { Issue.record("no log"); return }
    #expect(commits[0].short == "abcdef0" && commits[0].refs == [GitRef(name: "main", kind: .branch, head: true), GitRef(name: "v1", kind: .tag)] && commits[1].refs.isEmpty)
    let detail = #"{"type":"committed","folder":1,"hash":"h","body":"b","truncated":false,"files":[{"path":"a","added":1,"removed":0},{"path":"b.png","old":"a.png"}]}"#
    #expect(DaemonMsg(json: Data(detail.utf8)) == .committed(folder: 1, hash: "h", body: "b", files: [ChangedFile(path: "a", added: 1, removed: 0), ChangedFile(path: "b.png", old: "a.png")], truncated: false, problem: nil))
    #expect(DaemonMsg(json: Data(#"{"type":"diffed","folder":1,"path":"a","lines":[],"truncated":false,"commit":"h"}"#.utf8)) == .diffed(folder: 1, path: "a", lines: [], truncated: false, commit: "h"))
}

@Test func pullRequestsDecode() {
    let row = #""number":7,"title":"T","author":"a","head":"them:fast","base":"main","state":"open","fork":true,"at":5,"added":1,"removed":2"#
    let list = #"{"type":"pullList","folder":1,"me":"me","github":"g","open":9,"pulls":[{\#(row),"asked":true,"checks":{"passed":1,"failed":2,"running":0}},{\#(row)}]}"#
    guard case let .pullList(1, "me", "g", 9, pulls, nil, nil) = DaemonMsg(json: Data(list.utf8)) else { Issue.record("no list"); return }
    #expect(pulls[0].fork && pulls[0].checks?.failed == 2 && !pulls[1].conflicts && pulls[1].checks == nil)
    #expect(pulls[0].group(me: "me") == .asked && pulls[0].group(me: "a") == .yours && pulls[1].group(me: "me") == .others)
    let out = #"{"type":"pullList","folder":1,"me":"","github":"","open":0,"pulls":[],"need":"signIn","problem":"p"}"#
    #expect(DaemonMsg(json: Data(out.utf8)) == .pullList(folder: 1, me: "", github: "", open: 0, pulls: [], need: .signIn, problem: "p"))
    let read = #"{"type":"pullRead","folder":1,"number":7,"me":"me","github":"g","pull":{"pull":{\#(row)},"hash":"h","opened":1,"body":"b","commits":1,"log":[{"hash":"h","subject":"s","author":"a","at":1}],"checks":[{"name":"ci","state":"passed","secs":65}],"comments":[{"author":"a","at":2,"body":"b","path":"x","line":3,"old":true,"replies":[{"author":"b","at":3,"body":"c"}]}],"earlier":0}}"#
    guard case let .pullRead(1, 7, "me", "g", d?, nil, nil) = DaemonMsg(json: Data(read.utf8)) else { Issue.record("no pull request"); return }
    let lines = DiffLine.parse(["@@ -3,2 +3,2 @@", "-old", "+new", " same"])
    #expect(d.files == nil, "they come later")
    let files = #"{"type":"pullFiles","folder":1,"number":7,"hash":"h","files":[{"path":"x","added":1,"removed":0}],"truncated":false}"#
    guard case let .pullFiles(1, 7, "h", f) = DaemonMsg(json: Data(files.utf8)) else { Issue.record("no files"); return }
    #expect(f.files == [ChangedFile(path: "x", added: 1, removed: 0)] && !f.truncated && f.problem == nil)
    #expect(d.comments[0].replies?.count == 1 && lines.map(d.comments[0].isOn) == [false, true, false, false])
}

@Test func whatPeopleWriteOnGitHubIsReadInParts() {
    func read(_ s: String) -> [PullText] { PullText.read(s) }
    let u = URL(string: "https://x.y/a.png")!
    #expect(read("One\r\n<!-- a\nb -->\n- [x] Two `<b>`\n\n") == [.words("One\n\n\n- ☑ Two `<b>`")])
    #expect(read("a ![alt](https://x.y/a.png \"t\") b") == [.words("a "), .image(alt: "alt", url: u), .words(" b")])
    #expect(read("[![alt](https://x.y/a.png)](https://z)") == [.image(alt: "alt", url: u)])
    #expect(read(#"<a href="https://z"><img alt="alt" src="https://x.y/a.png"></a>"#) == [.image(alt: "alt", url: u)])
    #expect(read(#"See <a href="https://z">this</a>, Vec<T> & <b>bold</b>"#) == [.words("See [this](https://z), Vec<T> & **bold**")])
    let long = String(repeating: "a", count: 700)
    #expect(read("\(long)\n\nb\n\n# c") == [.words(long), .words("b\n\n# c")])
    #expect(read("```\n\(long)\n\nb\n\n```\n- c\n  d") == [.words("```\n\(long)\n\nb\n\n```\n- c\n  d")])
    #expect(read("![x](file:///etc/passwd)![x](http://x.y/a.png)").isEmpty)
    #expect(read("<details>\n<summary>More</summary>\n\n```\n</details> <!--\n```\nIn\n</details>\nOut") == [.fold(title: "More", [.words("```\n</details> <!--\n```\nIn")]), .words("Out")])
    #expect(read("Hi\n| a | b |\n|---|---|\nEnd") == [.words("Hi"), .table([["a", "b"]]), .words("End")])
    #expect(read("|a|\\||\n|:-|-:|\n|1||\n```\n|x|\n```") == [.table([["a", "|"], ["1", ""]]), .words("```\n|x|\n```")])
    #expect(read("> [!NOTE]\n> x") == [.words("> **Note**\n> x")])
    // Whatever it's made of, it's read in time to its length and nests only so far.
    #expect(read(String(repeating: "![", count: 60_000) + "](").count < 50)
    #expect(read(String(repeating: "é", count: 60_000)).allSatisfy { if case let .words(w) = $0 { w.count <= 3000 } else { false } })
    #expect(read(String(repeating: "|a", count: 30_000)) == [.table([Array(repeating: "a", count: 30)])])
    #expect(read(String(repeating: "- a\n", count: 16_000)).allSatisfy { if case let .words(w) = $0 { w.utf8.count < 7000 } else { false } })
    for s in ["<details>", "![", "<a <a ", "`", "<!--", "<b", "[![a](", "<a href='x'>", "|\n"] { #expect(read(String(repeating: s, count: 200_000 / s.count)).count < 100) }
}
