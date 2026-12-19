// SPDX-License-Identifier: Apache-2.0
import Foundation
@testable import Phone
import Shuttle
import Testing

private func decode<T: Decodable>(_ json: String) -> T { try! JSONDecoder().decode(T.self, from: Data(json.utf8)) }

private func session(_ id: String, folder: UInt32 = 1, state: String = "idle", active: Int = 1, archived: Bool = false) -> Session {
    decode(#"{"id":"\#(id)","folder":\#(folder),"agent":"claude","title":"\#(id)","state":"\#(state)","created":1,"active":\#(active),"archived":\#(archived),"chat":true}"#)
}

@MainActor @Test func chatDeltasMergeByIdAndAResetReplaces() {
    let r = Remote(macName: "Mac", dial: nil)
    r.follow("s")
    r.apply(.chat(session: "s", items: [ChatItem(id: 1, kind: .user("hi")), ChatItem(id: 2, kind: .text("Hel"))], reset: true))
    r.apply(.chat(session: "s", items: [ChatItem(id: 2, kind: .text("Hello")), ChatItem(id: 3, kind: .meta("done"))], reset: false))
    #expect(r.chats["s"]?.map(\.id) == [1, 2, 3])
    #expect(r.chats["s"]?[1].kind == .text("Hello"), "a growing item is updated in place")
    r.apply(.chat(session: "s", items: [ChatItem(id: 9, kind: .user("again"))], reset: true))
    #expect(r.chats["s"]?.map(\.id) == [9])
    r.apply(.chat(session: "other", items: [ChatItem(id: 1, kind: .user("x"))], reset: true))
    #expect(r.chats["other"] == nil, "only chats someone follows are kept")
}

@MainActor @Test func theOpenAskIsTheOneNotYetAnswered() {
    let r = Remote(macName: "Mac", dial: nil)
    r.follow("s")
    r.apply(.chat(session: "s", items: [
        ChatItem(id: 1, kind: .ask(request: "a", tool: "Bash", title: "Run?", arg: "ls", allowed: true)),
        ChatItem(id: 2, kind: .ask(request: "b", tool: "Bash", title: "Run?", arg: "rm", allowed: nil)),
    ], reset: true))
    #expect(r.ask(in: "s")?.request == "b")
    r.apply(.chat(session: "s", items: [ChatItem(id: 2, kind: .ask(request: "b", tool: "Bash", title: "Run?", arg: "rm", allowed: false))], reset: false))
    #expect(r.ask(in: "s") == nil, "answered on the Mac: the phone's card goes too")
}

@MainActor @Test func groupsAreFoldersWithLiveSessionsNewestFirst() {
    let r = Remote(macName: "Mac", dial: nil)
    let folders: [Folder] = [decode(#"{"id":1,"path":"/a","name":"a"}"#), decode(#"{"id":2,"path":"/b","name":"b"}"#), decode(#"{"id":3,"path":"/c","name":"c"}"#)]
    r.apply(.state(folders: folders, sessions: [session("old", active: 1), session("new", active: 5), session("gone", folder: 2, archived: true), session("c1", folder: 3)]))
    #expect(r.groups.map(\.folder.name) == ["a", "c"], "a folder with only archived sessions is left out")
    #expect(r.groups[0].sessions.map(\.id) == ["new", "old"])
    r.apply(.sessionRemoved(id: "c1"))
    #expect(r.groups.map(\.folder.name) == ["a"])
}

@Test func sessionLinesSayWhoAndWhat() {
    #expect(session("x", state: "needsYou").line == "Claude Code · needs you")
    #expect(session("x", state: "idle").line == "Claude Code · ready to review")
}

@MainActor @Test func terminalRowsKeepTheirTextAndShowTheCursor() {
    var g = Grid()
    var d = Data()
    func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8)) }
    u16(4); u16(1); u16(3); u16(0); d.append(1); d.append(0); u16(1); u16(0)
    for ch in "ok! ".unicodeScalars {
        withUnsafeBytes(of: ch.value.littleEndian) { d.append(contentsOf: $0) }
        d.append(contentsOf: [2, 0, 0, 0, 0, 0])
        withUnsafeBytes(of: Cell.Flag.fgIndexed.littleEndian) { d.append(contentsOf: $0) }
    }
    let applied = g.apply(d)
    #expect(applied)
    let row = TerminalPane.row(g, 0)
    #expect(String(row.characters) == "ok!▍", "the cursor sits on the last cell")
    #expect(row.runs.count == 2, "palette green, then the cursor in ink")
}

@Test func pairingLinksKeepNoSecretAfterUse() {
    let link = "nightkite://pair?key=ab&secret=cd&port=7347&hosts=1.2.3.4&name=Mac%20mini"
    var c = URLComponents(string: link)!
    c.queryItems = c.queryItems?.filter { $0.name != "secret" }
    #expect(c.string == "nightkite://pair?key=ab&port=7347&hosts=1.2.3.4&name=Mac%20mini")
    #expect(c.queryItems?.first { $0.name == "name" }?.value == "Mac mini")
}

/// The phone's model against a real loomd (over its local socket here, where Relay carries the same frames):
/// it connects, mirrors what the Mac has, starts a session, watches its terminal and types into it.
@MainActor @Test func theModelMirrorsARealMacAndDrivesIt() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/loomd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p loomd` first")
    let dir = FileManager.default.temporaryDirectory.appending(path: "phone-\(getpid())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let socket = dir.appending(path: "loomd.sock").path
    defer { try? FileManager.default.removeItem(at: dir) }
    let pid = Mutex<Int32>(0)
    let remote = Remote(macName: "Test Mac") {
        let c = try DaemonLauncher.connect(socket: socket, helper: helper)
        pid.write(c.daemonPID)
        return (c, "on this Mac")
    }
    defer { DaemonLauncher.stop(pid: pid.read()) }
    remote.start()
    try await until { remote.link == .online("on this Mac") }

    guard case let .folderChanged(folder) = await remote.request(.addFolder(path: dir.path)) else { Issue.record("no folder"); return }
    try await until { remote.folders.contains { $0.id == folder.id } }
    guard case let .sessionChanged(s) = await remote.request(.newSession(folder: folder.id, agent: .shell, cols: 80, rows: 24)), let t = s.terminal else {
        Issue.record("no session"); return
    }
    try await until { remote.groups.first?.sessions.first?.id == s.id }
    remote.watch(t)
    remote.input(Data("printf 'phone-%s\\n' ok\n".utf8), to: t)
    try await until { remote.grids[t].map { g in (0..<g.rows).contains { g.text(row: $0).contains("phone-ok") } } ?? false }
    remote.unwatch(t)
    #expect(remote.grids[t] == nil, "no screens once nobody looks")

    // Into the background and straight back, as the app does: one link again, and it works.
    remote.stop()
    remote.start()
    try await until { if case .online = remote.link { true } else { false } }
    try await Task.sleep(for: .milliseconds(300))  // the old connection's close arrives late, and must change nothing
    #expect(remote.link == .online("on this Mac"))
    guard case .state = await remote.request(.subscribe) else { Issue.record("no reply after coming back"); return }

    // A diff: the Mac answers `done`, then sends it on its own; the phone waits for that one.
    try "hello\n".write(to: dir.appending(path: "a.txt"), atomically: true, encoding: .utf8)
    guard case let .success(d) = await remote.diff("a.txt", in: folder.id) else { Issue.record("no diff"); return }
    #expect(!d.lines.isEmpty)
    remote.stop()
}

/// The demo does what a Mac would for everything the app offers, and never needs one.
@MainActor @Test func theDemoAnswersLikeAMac() async throws {
    let r = Remote.demo(beat: .milliseconds(1))
    r.start()  // as the app does: nothing to dial
    #expect(r.isDemo && r.session("csv")?.state == .needsYou)
    let ask = try #require(r.ask(in: "csv"))
    #expect(await r.answer(ask.request, allow: true, in: "csv") == nil)
    #expect(r.ask(in: "csv") == nil && r.session("csv")?.state == .working)
    try await until { r.session("csv")?.state == .idle }
    #expect(await r.answer(ask.request, allow: true, in: "csv") != nil, "answered once")

    guard case let .success(s) = await r.start(in: 1, agent: .claude, prompt: "Say hello", chat: true) else { Issue.record("not started"); return }
    try await until { r.session(s.id)?.state == .idle }
    #expect(r.chats[s.id]?.contains { if case let .text(t) = $0.kind { t.contains("demo") } else { false } } == true, "says it's a demo")

    #expect(await r.send("Wait", to: s.id) == nil)
    #expect(await r.interrupt(s.id) == nil)
    #expect(r.session(s.id)?.state == .idle)
    #expect(await r.set(s.id, model: "sonnet") == nil)
    #expect(r.chatInfo[s.id]?.model == "sonnet")
    for (folder, f) in r.files { for c in f.changed {
        guard case let .success(d) = await r.diff(c.path, in: folder) else { Issue.record("no diff"); return }
        #expect(!d.lines.isEmpty, "\(c.path) has something to show")
    } }
    #expect(await r.setView("dark", chat: false) == nil)
    let t = try #require(r.session("dark")?.terminal)
    #expect(r.grids[t].map { g in (0..<g.rows).contains { g.text(row: $0).contains("demo terminal") } } == true)
    guard case let .success(shell) = await r.start(in: 1, agent: .codex, prompt: "", chat: false) else { Issue.record("no terminal"); return }
    #expect(shell.agent == .codex && !shell.chat && shell.terminal != nil && shell.terminal != t, "a screen of its own")
    #expect(await r.end("flaky") == nil)
    #expect(r.session("flaky")?.state == .ended)
}

/// Leaving the demo while a reply is still being written must not bring the app down.
@MainActor @Test func theDemoCanBeLeftMidReply() async throws {
    var r: Remote? = .demo(beat: .milliseconds(40))
    _ = await r?.send("Hello", to: "dark")
    try await Task.sleep(for: .milliseconds(60))  // the words are coming
    weak let gone = r
    r = nil
    try await until { gone == nil }  // it finishes, then goes
}

/// Claude signed out, against a real loomd and a stand-in `claude`: the chat's turn fails to authenticate, so it shows
/// the sign-in card; switching to the terminal (the card's button) starts Claude there and types its /login.
@MainActor @Test func aSignedOutChatSignsInInItsTerminal() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/loomd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p loomd` first")
    let dir = FileManager.default.temporaryDirectory.appending(path: "signin-\(getpid())").resolvingSymlinksInPath()
    let config = dir.appending(path: "config"), folder = dir.appending(path: "work")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    // Trusted, so it starts as a chat; the stand-in fails every turn as a signed-out Claude does, and as a terminal
    // says what's typed into it.
    let fake = dir.appending(path: "claude")
    try #"""
    #!/bin/sh
    case " $* " in
    *" -p "*) while read -r line; do
        case "$line" in *'"type":"user"'*)
          echo '{"type":"system","subtype":"init","model":"claude-opus-5-5","permissionMode":"default"}'
          echo '{"type":"result","subtype":"success","is_error":true,"num_turns":0,"duration_ms":0,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}' ;;
        esac
      done ;;
    *) echo "Not logged in · run /login"; while read -r line; do echo "typed:$line"; done ;;
    esac
    """#.write(to: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    setenv("LOOM_CLAUDE", fake.path, 1)
    setenv("CLAUDE_CONFIG_DIR", config.path, 1)
    defer { unsetenv("LOOM_CLAUDE"); unsetenv("CLAUDE_CONFIG_DIR") }

    let socket = dir.appending(path: "loomd.sock").path
    let pid = Mutex<Int32>(0)
    let remote = Remote(macName: "Test Mac") {
        let c = try DaemonLauncher.connect(socket: socket, helper: helper)
        pid.write(c.daemonPID)
        return (c, "on this Mac")
    }
    defer { DaemonLauncher.stop(pid: pid.read()) }
    remote.start()
    try await until { remote.link == .online("on this Mac") }
    guard case let .folderChanged(f) = await remote.request(.addFolder(path: folder.path)) else { Issue.record("no folder"); return }
    // Trusted as loomd names the folder (/private/var/…, not /var/…).
    try #"{"projects":{"\#(f.path)":{"hasTrustDialogAccepted":true}}}"#.write(to: config.appending(path: ".claude.json"), atomically: true, encoding: .utf8)
    guard case let .sessionChanged(s) = await remote.request(.newSession(folder: f.id, agent: .claude, prompt: "hello", chat: true, cols: 80, rows: 24)) else {
        Issue.record("no session"); return
    }
    remote.follow(s.id)
    try await until { remote.session(s.id)?.state == .needsYou }
    #expect(remote.session(s.id)?.detail == "Sign in to Claude")
    try await until { remote.chats[s.id]?.contains { if case .signIn(_, "/login") = $0.kind { true } else { false } } == true }  // the card

    let chatProcess = remote.session(s.id)?.terminal
    #expect(await remote.setView(s.id, chat: false) == nil, "switching works while it waits to be signed in")
    try await until { remote.session(s.id).map { !$0.chat && $0.terminal != nil && $0.terminal != chatProcess } ?? false }
    let t = try #require(remote.session(s.id)?.terminal)
    remote.watch(t)
    try await until(15) { remote.grids[t].map { g in (0..<g.rows).contains { g.text(row: $0).contains("typed:/login") } } ?? false }
    remote.stop()
}

/// What Claude offers (the model and mode controls) is there at once after loomd restarts, though Claude takes a while
/// to say: the last answer shows first, then the fresh one replaces it.
@MainActor @Test func theControlsAreThereAtOnceAfterARestart() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../")
    let helper = root.appending(path: "target/debug/loomd").standardizedFileURL
    try #require(FileManager.default.isExecutableFile(atPath: helper.path), "run `cargo build -p loomd` first")
    // Short: a socket's path has to fit in 104 bytes.
    let dir = URL(filePath: "/tmp/loom-offers-\(getpid())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fake = dir.appending(path: "claude"), wait = dir.appending(path: "wait"), model = dir.appending(path: "model")
    try #"""
    #!/bin/sh
    while read -r line; do case "$line" in *initialize*)
      sleep "$(cat '\#(wait.path)')"; m=$(cat '\#(model.path)')
      echo '{"type":"control_response","response":{"subtype":"success","request_id":"loom-init","response":{"models":[{"value":"'$m'","resolvedModel":"claude-'$m'","displayName":"'$m'"}],"commands":[]}}}' ;;
    esac; done
    """#.write(to: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    func claude(says m: String, after s: String) throws {
        try m.write(to: model, atomically: true, encoding: .utf8)
        try s.write(to: wait, atomically: true, encoding: .utf8)
    }
    let socket = dir.appending(path: "loomd.sock").path
    let pid = Mutex<Int32>(0)
    let mac = { @MainActor in
        Remote(macName: "Test Mac") {
            let c = try DaemonLauncher.connect(socket: socket, helper: helper)
            pid.write(c.daemonPID)
            return (c, "on this Mac")
        }
    }
    defer { DaemonLauncher.stop(pid: pid.read()) }

    try claude(says: "first", after: "0")
    let before = mac()
    before.start()
    try await until { before.link == .online("on this Mac") }
    _ = await before.request(.setAgentPath(agent: .claude, path: fake.path))
    guard case let .folderChanged(f) = await before.request(.addFolder(path: dir.path)),
          case let .sessionChanged(s) = await before.request(.newSession(folder: f.id, agent: .claude, cols: 80, rows: 24)) else { Issue.record("no session"); return }
    before.follow(s.id)
    try await until { before.chatInfo[s.id]?.models.first?.id == "first" }
    try await until { FileManager.default.fileExists(atPath: dir.appending(path: "loomd.offers.json").path) }
    before.stop()
    DaemonLauncher.stop(pid: pid.read())

    try claude(says: "second", after: "3")
    let after = mac()
    after.start()
    try await until { after.session(s.id) != nil }
    let opened = ContinuousClock.now
    after.follow(s.id)
    try await until { after.chatInfo[s.id]?.models.isEmpty == false }
    #expect(after.chatInfo[s.id]?.models.first?.id == "first" && ContinuousClock.now - opened < .seconds(1), "the last answer, before Claude's had time")
    try await until { after.chatInfo[s.id]?.models.first?.id == "second" }
    after.stop()
}

@MainActor private func until(_ secs: Double = 10, _ done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(secs)
    while !done() {
        guard Date() < end else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// A value shared with a dial closure, which runs off the main actor.
final class Mutex<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func read() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func write(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

@MainActor @Test func filesAreKeptOnlyForWatchedFoldersAndOnlyWhatChanged() {
    let r = Remote(macName: "Mac", dial: nil)
    let entries = [FileEntry(path: "src", dir: true, status: "M"), FileEntry(path: "src/a.rs", status: "M", by: ["s1"]), FileEntry(path: "README.md"), FileEntry(path: "b.rs", status: "A", by: ["s2"])]
    r.apply(.files(folder: 1, branch: "main", files: entries, truncated: false))
    #expect(r.files[1] == nil, "nobody's looking at folder 1")
    r.watchFiles(1)
    r.watchFiles(1)
    r.apply(.files(folder: 1, branch: "main", files: entries, truncated: false))
    #expect(r.files[1]?.changed.map(\.path) == ["src/a.rs", "b.rs"], "changed files only, not folders or clean files")
    #expect(r.files[1]?.branch == "main")
    #expect(r.changed(by: session("s1")).map(\.path) == ["src/a.rs"])
    r.unwatchFiles(1)
    #expect(r.files[1] != nil, "still watched once")
    r.unwatchFiles(1)
    r.apply(.files(folder: 1, branch: "next", files: [], truncated: false))
    #expect(r.files[1]?.branch == "main", "unwatched: what it last showed stays, but it isn't kept current")
}

@MainActor @Test func limitsComeInTheMetersOrder() {
    let r = Remote(macName: "Mac", dial: nil)
    let later = Date.now.addingTimeInterval(3600)
    r.apply(.limits([Limit(window: "seven_day_opus", used: 5, resetsAt: later), Limit(window: "seven_day", used: 18, resetsAt: later), Limit(window: "five_hour", used: 42, resetsAt: later)], updated: 1))
    #expect(r.limits.map(\.window) == ["five_hour", "seven_day", "seven_day_opus"])
    #expect(r.limits.map(\.label) == ["Current session (5 hours)", "This week, all models", "This week, Opus"])
    #expect(Limit(window: "five_hour", used: 42, resetsAt: .now.addingTimeInterval(-1)).reset(at: .now) == "Started over")
}

@Test func diffLinesAreNumberedInTheNewFile() {
    let n = DiffView.numbered(["@@ -10,3 +12,4 @@ def x", " keep", "-gone", "\\ No newline at end of file", "+new", "+newer", " tail"])
    #expect(n.map(\.number) == [nil, 12, nil, nil, 13, 14, 15])
    #expect(n.map(\.mark) == ["@", " ", "-", "@", "+", "+", " "])
    #expect(n[2].text == "gone" && n[4].text == "new")
}

@Test func macPathsReadFromHome() {
    #expect(tilde("/Users/you/Code/atlas-api") == "~/Code/atlas-api")
    #expect(tilde("/opt/work") == "/opt/work")
}

@Test func theKiteCoversTheScreenBeforeTheAppIsUncovered() {
    // While the sky goes, the cloth is right over the screen: big, and its middle on it. By the end it has flown off.
    for t in stride(from: Opening.covered, through: Opening.covered + Opening.uncover, by: 0.02) {
        let k = Opening.flight.at(t)
        #expect(k.size > 3 && (0...Opening.canvas.width).contains(k.x) && k.y > -400)
    }
    let last = Opening.flight.at(Opening.end)
    #expect(last.y < -2000 && last.tail.allSatisfy { !CGRect(origin: .zero, size: Opening.canvas).contains($0) })
}
