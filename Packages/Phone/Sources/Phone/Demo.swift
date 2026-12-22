// SPDX-License-Identifier: Apache-2.0
import Foundation
import Shuttle

/// A made-up Mac, to look around before pairing (and for App Review, who have no Mac running Nightkite). It holds sample
/// sessions and answers what the app asks of a real one, on this iPhone: nothing is sent anywhere, and it says it's a
/// demo wherever a real agent would have replied.
@MainActor final class DemoMac {
    unowned let remote: Remote
    /// How long a pretend step takes.
    let beat: Duration
    private var next: UInt32 = 1000
    private var turns: [String: Task<Void, Never>] = [:]

    init(_ remote: Remote, beat: Duration) { (self.remote, self.beat) = (remote, beat) }

    func fill() {
        let now = UInt64(Date.now.timeIntervalSince1970)
        let sessions = [
            Self.session("csv", 1, "Add CSV export", "needsYou", "Wants to run bin/rails test", created: now - 900),
            Self.session("flaky", 1, "Fix flaky upload test", "idle", "", created: now - 4000),
            Self.session("dark", 2, "Dark mode for the product page", "idle", "", created: now - 9000),
        ]
        let csv: [ChatItem] = [
            .init(id: 1, kind: .user("Add CSV export to the reports page. Stream the rows, and add a test."), sent: (now - 120) * 1000),
            .init(id: 2, kind: .tool(.init(tool: "Read", arg: "app/controllers/reports_controller.rb", result: "48 lines"))),
            .init(id: 3, kind: .text("The page loads every report at once, so the export streams rows in **batches of 500**. Memory stays flat however long the report is.")),
            .init(id: 4, kind: .tool(.init(tool: "Write", arg: "app/exports/reports_csv.rb", result: "File created", diff: Self.lines["app/exports/reports_csv.rb"]!.dropFirst().map { $0 }, added: 7))),
            .init(id: 5, kind: .ask(request: "demo-ask", tool: "Bash", title: "Allow Claude to run this command?", arg: "bin/rails test", allowed: nil)),
        ]
        let flaky: [ChatItem] = [
            .init(id: 1, kind: .user("The upload test fails about one time in ten. Find out why."), sent: (now - 3900) * 1000),
            .init(id: 2, kind: .text("It compared timestamps made a millisecond apart. The test now freezes the clock, and 50 runs in a row passed.")),
            .init(id: 3, kind: .meta("Worked for 1m 12s · Opus")),
        ]
        let dark: [ChatItem] = [
            .init(id: 1, kind: .user("Give the product page a dark mode."), sent: (now - 8800) * 1000),
            .init(id: 2, kind: .text("Done. The colours come from one set of tokens now, so the next page needs no work of its own.")),
            .init(id: 3, kind: .meta("Worked for 2m 4s · Opus")),
        ]
        var info = ChatInfo()
        info.models = [.init(id: "opus", name: "Opus", detail: "Deep reasoning for complex work"), .init(id: "sonnet", name: "Sonnet", detail: "Fast and capable, for everyday tasks")]
        info.model = "opus"
        info.efforts = ["Auto", "Low", "Medium", "High"].map { .init(id: $0.lowercased(), name: $0) }
        info.effort = "auto"
        info.modes = [.init(id: "default", name: "Ask before edits", detail: "Asks before each edit and command"), .init(id: "plan", name: "Plan first", detail: "Reads and plans; changes nothing until you approve")]
        info.mode = "default"
        info.images = true
        let files: [UInt32: FolderFiles] = [
            1: .init(branch: "feat/csv-export", changed: [.init(path: "app/controllers/reports_controller.rb", status: "M", by: ["csv"]), .init(path: "app/exports/reports_csv.rb", status: "A", by: ["csv"])], truncated: false),
            2: .init(branch: "main", changed: [.init(path: "src/tokens.css", status: "M", by: ["dark"])], truncated: false),
        ]
        remote.preview(folders: [Self.folder(1, "atlas-api"), Self.folder(2, "storefront")], sessions: sessions, chats: ["csv": csv, "flaky": flaky, "dark": dark],
                       info: ["csv": info, "flaky": info, "dark": info], files: files,
                       limits: [.init(window: "five_hour", used: 42, resetsAt: .now.addingTimeInterval(9000)), .init(window: "seven_day", used: 18, resetsAt: .now.addingTimeInterval(300_000))],
                       via: "a demo on this iPhone")
    }

    /// What a Mac would reply.
    func answer(_ msg: ClientMsg) -> DaemonMsg {
        switch msg {
        case let .chatSend(session, text, images):
            say(session, .user(text), images: images.map(\.preview))
            turn(session) { demo in
                await demo.stream(session, "This is a demo, so nothing runs and nothing is sent. Paired with your Mac, this is where Claude's answer to “\(text.prefix(80))” would appear as it's written.")
                demo.say(session, .meta("Worked for a moment · demo"))
            }
        case let .chatAnswer(session, request, allow):
            guard let it = remote.chats[session]?.first(where: { if case .ask(request, _, _, _, nil) = $0.kind { true } else { false } }), case let .ask(_, tool, title, arg, _) = it.kind else { return .error("That’s been answered.") }
            remote.apply(.chat(session: session, items: [.init(id: it.id, kind: .ask(request: request, tool: tool, title: title, arg: arg, allowed: allow))], reset: false))
            turn(session) { demo in
                guard allow else { await demo.stream(session, "All right, I won’t run it. (This is a demo: nothing would have run.)"); return }
                demo.say(session, .tool(.init(tool: tool, arg: arg, result: "42 runs, 0 failures", output: ["42 runs, 96 assertions, 0 failures, 0 errors"])))
                await demo.stream(session, "The tests pass, so the export is ready to review. (This is a demo: no command ran.)")
                demo.say(session, .meta("Worked for 48s · Opus"))
            }
        case let .chatInterrupt(session):
            turns.removeValue(forKey: session)?.cancel()
            if let ask = remote.ask(in: session), let it = remote.chats[session]?.last(where: { if case .ask(ask.request, _, _, _, nil) = $0.kind { true } else { false } }) {
                remote.apply(.chat(session: session, items: [.init(id: it.id, kind: .ask(request: ask.request, tool: ask.tool, title: ask.title, arg: ask.arg, allowed: false))], reset: false))
            }
            say(session, .meta("Stopped by you"))
            set(session, "idle")
        case let .chatSet(session, model, effort, mode):
            var i = remote.chatInfo[session] ?? ChatInfo()
            i.model = model ?? i.model; i.effort = effort ?? i.effort; i.mode = mode ?? i.mode
            remote.apply(.chatInfo(session: session, info: i))
        case let .newSession(folder, agent, title, prompt, chat, _, _, _, _):
            next += 1
            let id = "demo-\(next)", now = UInt64(Date.now.timeIntervalSince1970)
            let s = Self.session(id, folder, title ?? prompt.map { String($0.prefix(48)) } ?? "New agent", "idle", "", created: now, agent: agent)
            remote.apply(.sessionChanged(s))
            guard chat else { return answer(.setView(session: id, chat: false)) }
            remote.follow(id)
            remote.apply(.chat(session: id, items: [], reset: true))
            if let info = remote.chatInfo["csv"] { remote.apply(.chatInfo(session: id, info: info)) }
            if let prompt { _ = answer(.chatSend(session: id, text: prompt)) }
            return .sessionChanged(remote.session(id) ?? s)
        case let .setView(session, chat):
            guard var s = remote.session(session) else { return .error("It’s gone.") }
            s.chat = chat
            s.terminal = nil
            if !chat {
                next += 1
                s.terminal = next
                remote.watch(next)
                remote.screen(next, Self.screen(cols: 80, rows: 24, lines: [s.agent.name, "", "> \(s.title)", "", "  This is a demo terminal. On your Mac it's the agent's", "  own, live: what you type here goes to it.", "", "> "], cursor: (2, 7)))
            }
            remote.apply(.sessionChanged(s))
            return .sessionChanged(s)
        case let .endSession(id):
            turns.removeValue(forKey: id)?.cancel()
            set(id, "ended")
        case let .resumeSession(id, _, _): set(id, "idle")
        case let .diff(folder, path): return .diffed(folder: folder, path: path, lines: Self.lines[path] ?? [], truncated: false)
        default: break
        }
        return .done
    }

    // MARK: Pretending

    private func turn(_ session: String, _ steps: @escaping @MainActor (DemoMac) async -> Void) {
        turns[session]?.cancel()
        set(session, "working", "Thinking")
        // It keeps the remote (and so this) until the reply is done: leaving the demo mid-reply lets go of both.
        turns[session] = Task { [remote, beat] in
            defer { withExtendedLifetime(remote) {} }
            try? await Task.sleep(for: beat)
            guard !Task.isCancelled else { return }
            await steps(self)
            if !Task.isCancelled { set(session, "idle") }
        }
    }

    /// Words arriving as an agent's do.
    private func stream(_ session: String, _ text: String) async {
        next += 1
        let id = next
        var shown = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            guard !Task.isCancelled else { return }
            shown += (shown.isEmpty ? "" : " ") + word
            remote.apply(.chat(session: session, items: [.init(id: id, kind: .text(shown))], reset: false))
            try? await Task.sleep(for: beat / 20)
        }
    }

    private func say(_ session: String, _ kind: ChatItem.Kind, images: [String] = []) {
        guard !Task.isCancelled else { return }
        next += 1
        remote.apply(.chat(session: session, items: [.init(id: next, kind: kind, sent: UInt64(Date.now.timeIntervalSince1970 * 1000), images: images)], reset: false))
    }

    private func set(_ id: String, _ state: String, _ detail: String = "") {
        guard var s = remote.session(id), let state = SessionState(rawValue: state) else { return }
        (s.state, s.detail, s.active) = (state, detail, UInt64(Date.now.timeIntervalSince1970))
        remote.apply(.sessionChanged(s))
    }

    // MARK: Samples

    private static let lines: [String: [String]] = [
        "app/exports/reports_csv.rb": ["@@ -0,0 +1,7 @@", "+class ReportsCsv", "+  BATCH = 500", "+", "+  def each", "+    @scope.find_each(batch_size: BATCH) { |r| yield row(r) }", "+  end", "+end"],
        "app/controllers/reports_controller.rb": ["@@ -4,4 +4,5 @@ def index", "     respond_to do |format|", "       format.html", "+      format.csv { stream_csv ReportsCsv.new(Report.recent) }", "     end", "   end"],
        "src/tokens.css": ["@@ -1,3 +1,4 @@", " :root {", "-  --ground: #fff;", "+  --ground: light-dark(#fff, #000);", "+  --text: light-dark(#000, #fff);", " }"],
    ]

    private static func decode<T: Decodable>(_ o: [String: Any]) -> T { try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: o)) }
    private static func folder(_ id: UInt32, _ name: String) -> Folder { decode(["id": id, "path": "/Users/you/code/\(name)", "name": name]) }
    private static func session(_ id: String, _ folder: UInt32, _ title: String, _ state: String, _ detail: String, created: UInt64, agent: Agent = .claude) -> Session {
        decode(["id": id, "folder": folder, "agent": agent.rawValue, "title": title, "state": state, "detail": detail, "created": created, "active": created, "chat": true])
    }

    /// A terminal screen's payload, as nightd packs one.
    private static func screen(cols: Int, rows: Int, lines: [String], cursor: (Int, Int)) -> Data {
        var d = Data()
        func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8)) }
        u16(cols); u16(rows); u16(cursor.0); u16(cursor.1); d.append(1); d.append(0); u16(rows)
        for r in 0..<rows {
            u16(r)
            let chars = Array((r < lines.count ? lines[r] : "").unicodeScalars)
            for c in 0..<cols {
                withUnsafeBytes(of: (c < chars.count ? chars[c].value : 32).littleEndian) { d.append(contentsOf: $0) }
                d.append(contentsOf: [UInt8](repeating: 0, count: 8))
            }
        }
        return d
    }
}
