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
        r.preview(folders: folders, sessions: sessions, chats: ["csv": chat], info: ["csv": info], grids: [7: grid], via: "direct over Tailscale")
        return r
    }

    static func screens() -> [(String, AnyView)] {
        let r = remote()
        let csv = r.session("csv")!
        var term = r.session("idx")!
        term.state = .needsYou
        term.detail = "Run bin/rails db:migrate?"
        return [
            ("agents", AnyView(AgentsView(remote: r, open: { _ in }, newAgent: {}))),
            ("chat", AnyView(ChatView(remote: r, session: csv))),
            ("chat-answered", AnyView(ChatView(remote: remote(answered: true), session: remote(answered: true).session("csv")!))),
            ("terminal", AnyView(TerminalPane(remote: r, session: term))),
            ("new-agent", AnyView(NewAgentSheet(remote: r, started: { _ in }, cancel: {}))),
            ("pair-scan", AnyView(PairView(step: .scan, failure: nil, camera: { Color(white: 0.11) }, paste: {}, cancel: {}, done: {}))),
            ("pair-compare", AnyView(PairView(step: .compare(digits: "4719"), failure: nil, camera: { EmptyView() }, paste: {}, cancel: {}, done: {}))),
            ("pair-done", AnyView(PairView(step: .paired(mac: "MacBook Pro", via: "direct over Tailscale"), failure: nil, camera: { EmptyView() }, paste: {}, cancel: {}, done: {}))),
        ]
    }

    static func run(out: URL) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [false, true] {
            for (name, view) in screens() {
                let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 390, height: 844), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = NSHostingView(rootView: view.frame(width: 390, height: 844).environment(\.colorScheme, dark ? .dark : .light))
                window.orderFrontRegardless()
                try? await Task.sleep(for: .milliseconds(700))
                let file = out.appending(path: "\(name)-\(dark ? "dark" : "light").png")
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

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/phone")
Task { @MainActor in
    await Render.run(out: out)
    exit(0)
}
app.run()
