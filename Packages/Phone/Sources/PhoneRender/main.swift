// SPDX-License-Identifier: Apache-2.0
// `swift run PhoneRender [out-dir]`: draws each phone screen at 390×844, light and dark, with the design's sample
// sessions, to PNGs, so they can be checked against the design's "Loom on iPhone" boards without a phone.
// Captures its own windows (glass and all) when it may; otherwise draws the view tree (no glass).
import AppKit
import Phone
import ScreenCaptureKit
import Shuttle
import SwiftUI

@MainActor
enum Render {
    static func decode<T: Decodable>(_ json: String) -> T { try! JSONDecoder().decode(T.self, from: Data(json.utf8)) }

    static func session(_ id: String, _ folder: UInt32, _ agent: String, _ title: String, _ state: String, chat: Bool, terminal: UInt32? = nil, active: Int) -> Session {
        decode(#"{"id":"\#(id)","folder":\#(folder),"agent":"\#(agent)","title":"\#(title)","state":"\#(state)","detail":"","terminal":\#(terminal.map(String.init) ?? "null"),"created":1,"active":\#(active),"chat":\#(chat)}"#)
    }

    /// A screen frame's payload for these lines (default colours; `green` rows in palette green).
    static func screen(cols: Int, rows: Int, lines: [String], green: Set<Int> = [], dim: Set<Int> = [], cursor: (Int, Int)) -> Data {
        var d = Data()
        func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8)) }
        u16(cols); u16(rows); u16(cursor.0); u16(cursor.1); d.append(1); d.append(0); u16(rows)
        for r in 0..<rows {
            u16(r)
            let chars = Array((r < lines.count ? lines[r] : "").unicodeScalars)
            for c in 0..<cols {
                let ch = c < chars.count ? chars[c].value : 32
                withUnsafeBytes(of: ch.littleEndian) { d.append(contentsOf: $0) }
                let flags: UInt16 = green.contains(r) ? Cell.Flag.fgIndexed : dim.contains(r) ? Cell.Flag.dim : 0
                d.append(contentsOf: [green.contains(r) ? 2 : 0, 0, 0, 0, 0, 0])
                withUnsafeBytes(of: flags.littleEndian) { d.append(contentsOf: $0) }
            }
        }
        return d
    }

    static func remote(answered: Bool = false) -> Remote {
        let r = Remote(macName: "MacBook Pro", dial: nil)
        let folders: [Folder] = [decode(#"{"id":1,"path":"/Users/you/code/atlas-api","name":"atlas-api"}"#), decode(#"{"id":2,"path":"/Users/you/code/loom-site","name":"loom-site"}"#)]
        let sessions = [
            session("csv", 1, "codex", "Add CSV export", answered ? "working" : "needsYou", chat: true, active: 100),
            session("auth", 1, "claude", "Fix flaky auth tests", "working", chat: true, active: 90),
            session("rust", 1, "claude", "Upgrade to Rust 1.92", "idle", chat: true, active: 80),
            session("idx", 1, "codex", "Search index rewrite", "ended", chat: false, terminal: 7, active: 70),
            session("nav", 2, "claude", "Fix nav on mobile", "working", chat: true, active: 60),
        ]
        let tool = { (id: UInt32, t: String, a: String, res: String?, diff: [String], add: UInt32) in
            ChatItem(id: id, kind: .tool(.init(tool: t, arg: a, result: res, diff: diff, added: add)))
        }
        var chat: [ChatItem] = [
            ChatItem(id: 1, kind: .user("Add CSV export to the reports page. Stream rows, don’t buffer the whole table. Add a test.")),
            ChatItem(id: 100, kind: .thinking("Streaming avoids holding the table in memory.", took: 6000)),
            tool(2, "Read", "app/controllers/reports_controller.rb", "212 lines", [], 0),
            tool(3, "Grep", "def index", "3 matches", [], 0),
            ChatItem(id: 4, kind: .text("Export streams rows with `CSV::Writer` in batches of 500, so memory stays flat on large reports. Sorting by date needs an index, so I added a migration.")),
            tool(5, "Edit", "/Users/you/code/atlas-api/app/exports/reports_csv.rb", nil, ["+class ReportsCsv", "+  BATCH = 500", "+  def each", "+    yield CSV.generate_line(HEADERS)"], 61),
        ]
        chat.append(answered
            ? ChatItem(id: 6, kind: .tool(.init(tool: "Bash", arg: "bin/rails db:migrate", note: "Migrate the development database", at: UInt64((Date.now.timeIntervalSince1970 - 26) * 1000))))
            : ChatItem(id: 6, kind: .ask(request: "r1", tool: "Bash", title: "Allow Codex to run this command?", arg: "bin/rails db:migrate", allowed: nil)))
        chat.append(ChatItem(id: 7, kind: .plan([.init(text: "Stream the rows", state: .completed), .init(text: "Add the index", state: .inProgress), .init(text: "Write the test", state: .pending)])))
        let lines = ["> Add CSV export to the reports page. Stream rows,", "  don't buffer the whole table. Add a test.", "", "• Explored app/controllers/reports_controller.rb",
                     "• Added app/exports/reports_csv.rb (+61)", "• Added test/exports/reports_csv_test.rb (+27)", "• New migration: add_index_reports_created_at", "Waiting for approval…"]
        var grid = Grid()
        grid.apply(screen(cols: 80, rows: 24, lines: lines, dim: [0, 1, 7], cursor: (0, 8)))
        var info = ChatInfo()
        info.models = [ChatChoice(id: "opus", name: "Opus 5.5"), ChatChoice(id: "haiku", name: "Haiku 5.5")]
        info.model = "opus"
        info.efforts = [ChatChoice(id: "high", name: "High")]
        info.effort = "high"
        info.modes = [ChatChoice(id: "default", name: "Ask before edits")]
        info.mode = "default"
        info.context = ChatContext(used: 53000, max: 1_000_000)
        info.images = true
        let changed = [
            FileEntry(path: "app/exports/reports_csv.rb", status: "A", by: ["csv"]),
            FileEntry(path: "test/exports/reports_csv_test.rb", status: "A", by: ["csv"]),
            FileEntry(path: "app/controllers/reports_controller.rb", status: "M", by: ["csv"]),
            FileEntry(path: "test/models/upload_test.rb", status: "M", by: ["auth"]),
            FileEntry(path: "db/schema.rb", status: "M"),
        ]
        let files: [UInt32: FolderFiles] = [1: FolderFiles(branch: "feat/csv-export", changed: changed, truncated: false), 2: FolderFiles(branch: "main", changed: [FileEntry(path: "src/nav.css", status: "M", by: ["nav"])], truncated: false)]
        let soon = Date.now.addingTimeInterval(3 * 3600), monday = Date.now.addingTimeInterval(4 * 86400)
        let limits = [Limit(window: "seven_day", used: 18, resetsAt: monday), Limit(window: "five_hour", used: 42, resetsAt: soon)]
        r.preview(folders: folders, sessions: sessions, chats: ["csv": chat], info: ["csv": info], grids: [7: grid], files: files, limits: limits, via: "direct over Tailscale")
        return r
    }

    /// What Claude offers in a chat, as loomd describes it, for the model and mode sheets.
    static var choices: ChatInfo {
        var i = ChatInfo()
        i.models = [ChatChoice(id: "haiku", name: "Haiku", detail: "Fastest, for quick answers"), ChatChoice(id: "sonnet", name: "Sonnet", detail: "Fast and capable, for everyday tasks"),
                    ChatChoice(id: "fable", name: "Fable", detail: "The most capable, for the hardest work"), ChatChoice(id: "opus", name: "Opus", detail: "Deep reasoning for complex work")]
        i.model = "opus"
        i.efforts = ["Auto", "Low", "Medium", "High", "Extra", "Max"].map { ChatChoice(id: $0.lowercased(), name: $0) }
        i.effort = "auto"
        i.modes = [ChatChoice(id: "default", name: "Ask before edits", detail: "Asks before each edit and command"), ChatChoice(id: "acceptEdits", name: "Accept edits", detail: "Edits files without asking; asks before commands"),
                   ChatChoice(id: "plan", name: "Plan first", detail: "Reads and plans; changes nothing until you approve"), ChatChoice(id: "auto", name: "Auto", detail: "Decides what's safe to run by itself")]
        return i
    }

    static func screens() -> [(String, AnyView)] {
        let r = remote()
        let csv = r.session("csv")!
        var term = r.session("idx")!
        term.state = .needsYou
        term.detail = "Run bin/rails db:migrate?"
        let demo = Remote.demo()
        var over = csv
        over.state = .ended
        return [
            ("agents", AnyView(AgentsView(remote: r, open: { _ in }, newAgent: {}))),
            ("folders", AnyView(FoldersView(remote: r))),
            ("folder", AnyView(FolderView(remote: r, id: 1, changes: true, newAgent: { _ in }))),
            ("diff", AnyView(DiffView(remote: r, folder: 1, path: "app/exports/reports_csv.rb", lines: ["@@ -0,0 +1,12 @@", "+# Streams a report as CSV, a batch at a time.", "+class ReportsCsv", "+  include Enumerable", "+  BATCH = 500", "+", "+  def each", "+    yield CSV.generate_line(HEADERS)", "+    @scope.find_each(batch_size: BATCH) do |r|", "+      yield CSV.generate_line(row(r))", "+    end", "+  end", "+end"]))),
            ("session-info", AnyView(SessionInfoSheet(remote: r, id: "csv", done: {}))),
            ("search", AnyView(SearchView(remote: r, query: "csv"))),
            ("mac", AnyView(MacView(remote: r, forget: {}))),
            ("demo", AnyView(AgentsView(remote: demo, open: { _ in }, newAgent: {}))),
            ("demo-chat", AnyView(ChatView(remote: demo, session: demo.session("csv")!))),
            ("demo-mac", AnyView(MacView(remote: demo, forget: {}))),
            ("model-sheet", AnyView(ModelSheet(info: choices, choose: { _, _ in true }, done: {}))),
            ("mode-sheet", AnyView(ModeSheet(modes: choices.modes, chosen: "default", pick: { _ in }, done: {}))),
            ("chat", AnyView(ChatView(remote: r, session: csv))),
            ("chat-ended", AnyView(ChatView(remote: r, session: over))),
            ("chat-answered", AnyView(ChatView(remote: remote(answered: true), session: remote(answered: true).session("csv")!))),
            ("terminal", AnyView(TerminalPane(remote: r, session: term))),
            ("new-agent", AnyView(NewAgentSheet(remote: r, started: { _ in }, cancel: {}))),
            ("pair-scan", AnyView(PairView(step: .scan, failure: nil, camera: { Color(white: 0.11) }, paste: {}, cancel: {}, done: {}))),
            ("pair-compare", AnyView(PairView(step: .compare(digits: "4719"), failure: nil, camera: { EmptyView() }, paste: {}, cancel: {}, done: {}))),
            ("pair-done", AnyView(PairView(step: .paired(mac: "MacBook Pro", via: "direct over Tailscale"), failure: nil, camera: { EmptyView() }, paste: {}, cancel: {}, done: {}))),
        ]
    }

    /// The opening at fixed moments, for a frame strip.
    /// Through each weft's pass (the top from 0.7 s, the bottom from 0.8, the orange from 1.0), then the shed.
    static let openingTimes = [0.0, 0.3, 0.55, 0.8, 1.05, 1.3, 1.55, 1.8, 1.95, 2.1, 2.3, 2.6, 2.95, 3.2]

    static func run(out: URL, opening: Bool) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let shots: [(String, AnyView)] = opening
            ? openingTimes.map { t in ("opening-\(String(format: "%.2f", t))", AnyView(ZStack { Color(white: 0.95); OpeningCurtain(t: t) })) }
            : screens()
        for dark in opening ? [false] : [false, true] {
            for (name, view) in shots {
                let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 390, height: 844), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = NSHostingView(rootView: view.frame(width: 390, height: 844).environment(\.colorScheme, dark ? .dark : .light))
                window.orderFrontRegardless()
                try? await Task.sleep(for: .milliseconds(700))
                let file = out.appending(path: opening ? "\(name).png" : "\(name)-\(dark ? "dark" : "light").png")
                let png: Data?
                if let content = try? await SCShareableContent.currentProcess,
                   let sc = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
                    let config = SCStreamConfiguration()
                    config.width = 780
                    config.height = 1688
                    let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
                    png = image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
                } else {
                    let v = window.contentView!
                    let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                    v.cacheDisplay(in: v.bounds, to: rep)
                    png = rep.representation(using: .png, properties: [:])
                }
                try? png?.write(to: file)
                print(file.path)
                window.orderOut(nil)
            }
        }
    }
}

/// The chat as it's used: a message sent, the reply streaming in, the keyboard up and down. Frames on the way, to see
/// that the newest words stay above the reply box (and the keyboard) throughout.
@MainActor final class Keyboard: ObservableObject { @Published var height: CGFloat = 0 }

extension Render {
    static func motion(out: URL) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let r = remote(answered: true)
        var s = r.session("rust")!
        s.state = .idle
        var items: [ChatItem] = (0..<14).map { i in ChatItem(id: UInt32(i + 1), kind: i % 2 == 0 ? .user("Message \(i / 2 + 1) from you") : .text("Reply \(i / 2 + 1): " + String(repeating: "words that fill a line ", count: 4))) }
        func show() { r.preview(folders: r.folders, sessions: r.sessions.map { $0.id == s.id ? s : $0 }, chats: ["rust": items], info: [:], via: "direct") }
        show()
        let kb = Keyboard()
        struct Host: View {
            let remote: Remote; let session: () -> Session; @ObservedObject var kb: Keyboard
            var body: some View { ChatView(remote: remote, session: session()).safeAreaInset(edge: .bottom, spacing: 0) { Color.gray.opacity(0.5).frame(height: kb.height) } }
        }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 390, height: 844), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(remote: r, session: { r.session("rust")! }, kb: kb).frame(width: 390, height: 844))
        window.orderFrontRegardless()
        var n = 0
        func shot(_ name: String) async {
            n += 1
            guard let content = try? await SCShareableContent.currentProcess,
                  let sc = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return }
            let config = SCStreamConfiguration()
            config.width = 390
            config.height = 844
            let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
            try? image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }?.write(to: out.appending(path: String(format: "%02d-%@.png", n, name)))
        }
        try? await Task.sleep(for: .milliseconds(800)); await shot("start")
        items.append(ChatItem(id: 50, kind: .user("A new message, just sent")))
        s.state = .working; show()
        try? await Task.sleep(for: .milliseconds(500)); await shot("sent")
        var reply = ""
        for k in 0..<12 {
            reply += "The reply streams in, word by word, line after line. "
            if items.last?.id == 51 { items.removeLast() }
            items.append(ChatItem(id: 51, kind: .text(reply))); show()
            try? await Task.sleep(for: .milliseconds(120))
            if k % 4 == 3 { await shot("streaming") }
        }
        s.state = .idle; show()
        try? await Task.sleep(for: .milliseconds(500)); await shot("done")
        withAnimation(.spring(duration: 0.35)) { kb.height = 320 }
        try? await Task.sleep(for: .milliseconds(150)); await shot("keyboard-rising")
        try? await Task.sleep(for: .milliseconds(500)); await shot("keyboard-up")
        for h in stride(from: 300.0, through: 0, by: -100) { kb.height = h; try? await Task.sleep(for: .milliseconds(60)); await shot("keyboard-dragged-\(Int(h))") }
        try? await Task.sleep(for: .milliseconds(400)); await shot("keyboard-down")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
let out = URL(fileURLWithPath: args.first ?? "build/phone")
Task { @MainActor in
    if CommandLine.arguments.contains("--chat-motion") { await Render.motion(out: out) } else {
        await Render.run(out: out, opening: CommandLine.arguments.contains("--opening"))
    }
    exit(0)
}
app.run()
