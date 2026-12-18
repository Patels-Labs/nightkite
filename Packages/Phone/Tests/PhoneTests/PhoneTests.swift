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
    let link = "loom://pair?key=ab&secret=cd&port=7347&hosts=1.2.3.4&name=Mac%20mini"
    var c = URLComponents(string: link)!
    c.queryItems = c.queryItems?.filter { $0.name != "secret" }
    #expect(c.string == "loom://pair?key=ab&port=7347&hosts=1.2.3.4&name=Mac%20mini")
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

@Test func theOpeningStartsOnBlueAndEndsWithTheShedOpen() {
    // The first frame is the launch screen: nothing laid yet. By the end, the cloth has parted past the screen.
    #expect(Opening.out(-1) == 0 && Opening.out(2) == 1)
    #expect(Opening.inOut(0.5) == 0.5)
    #expect(Opening.end > Opening.parts && Opening.parts > Opening.landed)
    #expect(OpeningCurtain.threads.allSatisfy { $0.at + $0.length + Opening.lead <= Opening.landed + 0.01 }, "every thread is laid by the time the orange lands")
}
