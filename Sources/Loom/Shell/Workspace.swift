import AppKit
import Shuttle

/// What the window shows: the open tabs (sessions) and which one is in front. Kept across launches, per daemon.
@MainActor @Observable
final class Workspace {
    static let shared = Workspace()
    private static let key = "workspace:" + Daemon.socket

    private(set) var tabs: [String] = []
    var selected: String? { didSet { save() } }
    var newAgentShown = false

    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: Self.key)
        tabs = saved?["tabs"] as? [String] ?? []
        selected = saved?["selected"] as? String
    }

    func open(_ id: String) {
        if !tabs.contains(id) { tabs.append(id) }
        selected = id
    }

    func close(_ id: String) {
        guard let i = tabs.firstIndex(of: id) else { return }
        tabs.remove(at: i)
        if selected == id { selected = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)] }
        save()
    }

    /// Tabs whose session still exists, in tab order.
    func openSessions(in d: Daemon) -> [Session] {
        tabs.compactMap { id in d.sessions.first { $0.id == id } }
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
                newAgentShown = true
            }
        }
    }

    /// The folder New Agent starts in, when something (Open Folder) chose it.
    var newAgentFolder: UInt32?

    private func save() {
        var saved: [String: Any] = ["tabs": tabs]
        saved["selected"] = selected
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
