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

    private(set) var tabs: [String] = []
    var selected: String? { didSet { save() } }
    var newAgentShown = false { didSet { if !newAgentShown { newAgentPrompt = nil } } }
    /// What New Agent's prompt starts with, when something (the palette) chose it.
    var newAgentPrompt: String?
    var paletteShown = false {
        didSet {
            if paletteShown { newAgentShown = false }
            // Back to the terminal in front, which lost the keyboard to the palette's field.
            else { DispatchQueue.main.async { TerminalView.refocus() } }
        }
    }

    /// Runs a menu command only while the main window is in front, not Settings.
    static func inMain(_ action: () -> Void) {
        if NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") == true { action() }
    }
    /// The folder the overview shows: that of the last session in front.
    var folder: UInt32? { didSet { if folder != oldValue { save() } } }
    /// A Settings page to show when its window opens (`Page/Sub`, as `--snapshot-settings` spells it).
    var settingsPage: String?
    /// Review's notes on changed lines, not yet sent to the agent that changed them.
    var notes: [ReviewNote] = []
    /// What you've typed to each chat and not sent yet, so it survives switching sessions and views.
    var drafts: [String: String] = [:]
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
        tabs.remove(at: i)
        if selected == id { selected = tabs.isEmpty ? Self.overview : tabs[min(i, tabs.count - 1)] }
        save()
    }

    /// ⌘1 is the overview, ⌘2… the tabs after it.
    func selectTab(_ n: Int) {
        if n == 1 { selected = Self.overview } else if tabs.indices.contains(n - 2) { selected = tabs[n - 2] }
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
        let live = Set(sessions.filter { !$0.archived }.map(\.id)).union(Self.views)
        let kept = tabs.filter(live.contains)
        if kept != tabs { tabs = kept }
        guard let s = selected, s != Self.overview else { save(); return }
        if !live.contains(s) { selected = tabs.last ?? Self.overview } else if !tabs.contains(s) { tabs.append(s) }
        save()
    }

    /// Asks for a folder, opens it, then offers to start an agent in it.
    func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if case let .folderChanged(f) = await Daemon.shared.request(.addFolder(path: url.path)) {
                newAgentFolder = f.id
                folder = f.id
                try? await Task.sleep(for: .milliseconds(100))  // the toolbar (the popover's anchor) appears with the first folder
                newAgentShown = true
            }
        }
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
    var name: String {
        switch self {
        case .shell: "Terminal"
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    var symbol: String {
        switch self {
        case .shell: "terminal"
        case .claude: "sparkle"
        case .codex: "chevron.left.forwardslash.chevron.right"
        }
    }
}

extension Session {
    /// "Claude Code · Running tests" — the agent, then what it's doing.
    var summary: String {
        let doing = detail.isEmpty ? state.label : detail
        return "\(agent.name) · \(doing)"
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

    var running: Bool { self == .starting || self == .working }
}
