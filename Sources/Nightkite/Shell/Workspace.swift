// SPDX-License-Identifier: Apache-2.0
import AppKit
import Shuttle

/// What the window shows: the open tabs (sessions) and which one is in front. Kept across launches, per daemon.
@MainActor @Observable
final class Workspace {
    static let shared = Workspace()
    private static let key = "workspace:" + Daemon.socket
    /// The overview tab: every session of a folder as a tile. Always there, never in `tabs`.
    static let overview = "overview"
    /// Tabs that aren't sessions: every session that mentions `query`, and the archive. They sit in `tabs` like sessions.
    static let search = "search"
    static let archive = "archive"
    /// The folder's changes, by the agent that made them.
    static let review = "review"
    static let views: Set<String> = [overview, search, archive, review]

    /// What the overview shows of its folder.
    enum Shows: String, CaseIterable { case agents = "Agents", history = "History", pulls = "Pull Requests" }
    var shows = Shows.agents { didSet { if shows != .history { commitFile = nil } } }
    /// The commit chosen there, and the file of it that shows in place of the graph.
    var commit: String? { didSet { if commit != oldValue { commitFile = nil } } }
    var commitFile: ChangedFile?

    func showOverview(_ shows: Shows) {
        self.shows = shows
        selected = Self.overview
    }

    /// What a pull request's tab shows of it, and which of its files.
    struct PullView: Equatable {
        enum Part: String, CaseIterable { case conversation = "Conversation", changes = "Changes", commits = "Commits" }
        var part = Part.conversation
        var file: String?
    }

    /// By tab. Not kept across launches: a pull request opens with its conversation.
    var pullViews: [String: PullView] = [:]

    /// A pull request's tab: `p:<folder>:<number>`.
    static func pull(_ key: Daemon.PullKey) -> String { "p:\(key.folder):\(key.number)" }

    static func parsePull(_ id: String) -> Daemon.PullKey? {
        let parts = id.split(separator: ":")
        guard parts.count == 3, parts[0] == "p", let f = UInt32(parts[1]), let n = Int(parts[2]) else { return nil }
        return .init(folder: f, number: n)
    }

    func openPull(_ key: Daemon.PullKey) {
        folder = key.folder
        open(Self.pull(key))
    }

    private(set) var tabs: [String] = []
    var selected: String? { didSet { save() } }
    var newAgentShown = false { didSet { if !newAgentShown { newAgentPrompt = nil } } }
    /// What New Agent's prompt starts with, when something (the palette) chose it.
    var newAgentPrompt: String?
    var paletteShown = false {
        didSet {
            guard paletteShown != oldValue else { return }
            if paletteShown {
                newAgentShown = false
                before = NSApp.keyWindow?.firstResponder as? NSView
            } else {
                // Back to whatever had the keyboard before the palette's field took it (a chat, the editor, a
                // terminal), unless what's in front changed; then the terminal in front, if any.
                let view = before
                before = nil
                DispatchQueue.main.async {
                    if let view, let w = view.window, w.isKeyWindow, w.firstResponder is NSTextView || w.firstResponder === w {
                        w.makeFirstResponder(view)
                    } else {
                        TerminalView.refocus()
                    }
                }
            }
        }
    }
    /// What had the keyboard when the palette opened.
    @ObservationIgnored private weak var before: NSView?

    /// Runs a menu command only while the main window is in front, not Settings.
    static func inMain(_ action: () -> Void) {
        if NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") == true, !Welcome.shared.shown { action() }
    }
    /// The folder the overview shows: that of the last session in front.
    var folder: UInt32? { didSet { if folder != oldValue { commit = nil; save() } } }
    /// How each Markdown tab shows: source, both, or the preview.
    var markdownModes: [String: MarkdownMode] = [:]
    enum MarkdownMode: String, CaseIterable { case source = "Source", split = "Split", preview = "Preview" }

    /// A file's tab: `f:<folder>:<path in it>`.
    static func file(_ folder: UInt32, _ path: String) -> String { "f:\(folder):\(path)" }

    static func parseFile(_ id: String) -> (folder: UInt32, path: String)? {
        guard id.hasPrefix("f:") else { return nil }
        let rest = id.dropFirst(2)
        guard let colon = rest.firstIndex(of: ":"), let f = UInt32(rest[..<colon]) else { return nil }
        return (f, String(rest[rest.index(after: colon)...]))
    }

    /// Opens a file of a folder in a tab of its own.
    func openFile(_ folder: UInt32, _ path: String) {
        self.folder = folder
        open(Self.file(folder, path))
    }

    /// Opens a file by its full path, in the folder that holds it; outside every folder, in its default app.
    func openFile(at absolute: String) {
        let holder = Daemon.shared.folders.filter { absolute.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
        guard let f = holder else { NSWorkspace.shared.open(URL(fileURLWithPath: absolute)); return }
        openFile(f.id, String(absolute.dropFirst(f.path.count + 1)))
    }

    /// A Settings page to show when its window opens (`Page/Sub`, as `--snapshot-settings` spells it).
    var settingsPage: String?
    /// Review's notes on changed lines, not yet sent to the agent that changed them.
    var notes: [ReviewNote] = []
    /// What you've typed to each chat and not sent yet, so it survives switching sessions and views.
    var drafts: [String: String] = [:]
    /// Messages typed while a chat's agent worked, sent when it's done (kept here so switching tabs doesn't lose them).
    var queued: [String: (text: String, attachments: [Attachment])] = [:]
    /// What the sidebar's search field holds; the search tab looks for it.
    var query = "" { didSet { if query != oldValue { save() } } }
    /// The search tab's filter: archived sessions only (true), the rest (false), or all (nil).
    var searchArchived: Bool?
    /// What the search tab is looking for.
    var searchKey: Daemon.SearchKey {
        // Capped as the daemon caps it (Unicode scalars), so its answer carries the same query.
        let q = query.trimmingCharacters(in: .whitespaces).unicodeScalars.prefix(200)
        return .init(query: String(String.UnicodeScalarView(q)), archived: searchArchived)
    }

    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.key)
        tabs = saved?["tabs"] as? [String] ?? []
        selected = saved?["selected"] as? String ?? Self.overview
        query = saved?["query"] as? String ?? ""
        folder = (saved?["folder"] as? NSNumber)?.uint32Value ?? (saved?["folder"] as? String).flatMap { UInt32($0) }
    }

    func open(_ id: String) {
        if !tabs.contains(id) { tabs.append(id) }
        selected = id
    }

    func close(_ id: String) {
        guard let i = tabs.firstIndex(of: id) else { return }
        if let (f, path) = Self.parseFile(id), let folder = Daemon.shared.folders.first(where: { $0.id == f }) {
            let url = URL(fileURLWithPath: folder.path).appending(path: path)
            if let doc = FileDoc.existing(url), doc.dirty {
                let a = NSAlert()
                a.messageText = "Save changes to “\(url.lastPathComponent)”?"
                a.informativeText = "Your changes are lost if you don’t save them."
                a.addButton(withTitle: "Save")
                a.addButton(withTitle: "Don’t Save")
                a.addButton(withTitle: "Cancel")
                switch a.runModal() {
                case .alertFirstButtonReturn:
                    do { try doc.save() } catch {
                        NSAlert.show("Couldn’t save “\(url.lastPathComponent)”", error.localizedDescription)
                        return
                    }
                case .alertSecondButtonReturn: break
                default: return
                }
            }
            FileDoc.closed(url)
        }
        tabs.remove(at: i)
        pullViews[id] = nil
        if selected == id { selected = tabs.isEmpty ? Self.overview : tabs[min(i, tabs.count - 1)] }
        save()
    }

    /// ⌘1 is the overview of the agents, ⌘2… the tabs after it.
    func selectTab(_ n: Int) {
        if n == 1 { showOverview(.agents) } else if tabs.indices.contains(n - 2) { selected = tabs[n - 2] }
    }

    /// ⌘J: the next session that needs you, oldest question first, cycling past the one in front.
    func nextNeedingYou(in sessions: [Session]) {
        let waiting = sessions.filter { $0.state == .needsYou && !$0.archived }.sorted { $0.active < $1.active }
        guard !waiting.isEmpty else { NSSound.beep(); return }
        let after = waiting.firstIndex { $0.id == selected }.map { $0 + 1 } ?? 0
        open(waiting[after % waiting.count].id)
    }

    /// Drops tabs whose session is gone or archived; the session in front always has a tab.
    func prune(to sessions: [Session]) {
        let folders = Daemon.shared.folders
        // File and pull request tabs stay while their folder does; a removed folder's go, unsaved edits and all.
        let files = tabs.filter { id in (Self.parseFile(id)?.folder ?? Self.parsePull(id)?.folder).map { f in folders.contains { $0.id == f } } ?? false }
        FileDoc.keep(under: folders.map(\.path))
        let live = Set(sessions.filter { !$0.archived }.map(\.id)).union(Self.views).union(files)
        let kept = tabs.filter(live.contains)
        if kept != tabs { tabs = kept }
        guard let s = selected, s != Self.overview else { save(); return }
        if !live.contains(s) { selected = tabs.last ?? Self.overview } else if !tabs.contains(s) { tabs.append(s) }
        save()
    }

    /// Asks for a folder, opens it, then offers to start an agent in it (once the welcome has gone).
    func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if case let .folderChanged(f) = await Daemon.shared.request(.addFolder(path: url.path)) {
                folder = f.id
                guard !Welcome.shared.shown else { return }  // the welcome lists it; agents can wait for the app
                newAgentFolder = f.id
                try? await Task.sleep(for: .milliseconds(100))  // the toolbar (the popover's anchor) appears with the first folder
                newAgentShown = true
            }
        }
    }

    /// Takes the folder out of Nightkite: its sessions end and go (asked first, if it has any), its files stay where they are.
    func removeFolder(_ folder: Folder) {
        let daemon = Daemon.shared
        let n = daemon.sessions.count { $0.folder == folder.id }
        if n > 0 {
            let a = NSAlert()
            a.messageText = "Remove “\(folder.name)” from Nightkite?"
            a.informativeText = "Its \(n == 1 ? "session ends and is" : "\(n) sessions end and are") deleted. The folder and its files stay on disk."
            a.addButton(withTitle: "Remove")
            a.addButton(withTitle: "Cancel")
            a.buttons.first?.hasDestructiveAction = true
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await daemon.request(.removeFolder(id: folder.id)) }
    }

    /// The folder New Agent starts in, when something (Open Folder) chose it.
    var newAgentFolder: UInt32?

    private func save() {
        var saved: [String: Any] = ["tabs": tabs]
        saved["selected"] = selected
        saved["folder"] = folder.map { NSNumber(value: $0) }
        saved["query"] = query
        UserDefaults.standard.set(saved, forKey: Self.key)
    }
}

extension Agent {
    var symbol: String {
        switch self {
        case .shell: "terminal"
        case .claude: "sparkle"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .acp: "circle.hexagongrid"
        }
    }
}

extension Session {
    /// "Claude Code · Running tests" — the agent, then what it's doing.
    @MainActor var summary: String {
        let doing = detail.isEmpty ? state.label : detail
        return "\(agentName) · \(doing)"
    }
}

extension Session {
    /// As people call its agent: an ACP agent by its own name.
    @MainActor var agentName: String {
        guard agent == .acp else { return agent.name }
        return Daemon.shared.agents.first { $0.id == acp }?.name ?? agent.name
    }
}

extension SessionState {
    var label: String {
        switch self {
        case .starting: "Starting"
        case .working: "Working"
        case .needsYou: "Needs you"
        case .idle: "Ready"
        case .ended: "Ended"
        }
    }
}
