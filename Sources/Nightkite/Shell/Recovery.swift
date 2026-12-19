// SPDX-License-Identifier: Apache-2.0
import AppKit
import Shuttle

/// Ways back from what went wrong: an agent the shell couldn't find, a folder that moved; and the folders you had.
@MainActor enum Recovery {
    /// Asks for the agent's program and has nightd run it from there. True once it's set.
    static func choose(_ agent: Agent) async -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        panel.message = "Choose the \(agent.name) program."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            NSAlert.show("“\(url.lastPathComponent)” isn’t a program", "Choose the \(agent.name) program itself, usually in /opt/homebrew/bin or ~/.local/bin.")
            return false
        }
        if case .done = await Daemon.shared.request(.setAgentPath(agent: agent, path: url.path)) { return true }
        return false
    }

    /// Asks where a moved folder is now; it keeps its sessions there.
    static func locate(_ folder: Folder) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Where is \(folder.name) now?"
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if case let .error(message) = await Daemon.shared.request(.moveFolder(id: folder.id, path: url.path)) {
                NSAlert.show("Couldn’t open \(url.lastPathComponent) as \(folder.name)", message)
            }
        }
    }

    /// The PATH's folders as the login shell agents start in sees them, ~-abbreviated; fetched once.
    static func loginPath() async -> [String] {
        if let cached = pathCache { return cached }
        let out = await AgentsPage.shell("printf '%s' \"$PATH\"")
        let dirs = out.split(separator: "\n").last.map { $0.split(separator: ":").map { ($0 as NSString).abbreviatingWithTildeInPath } } ?? []
        pathCache = dirs
        return dirs
    }
    private static var pathCache: [String]?
}

/// Folders you've opened, newest first, so a removed one is easy to open again.
@MainActor enum RecentFolders {
    struct Entry: Hashable {
        let path: String
        let date: Date
        var name: String { (path as NSString).lastPathComponent }
    }

    private static let key = "recentFolders"

    static var all: [Entry] {
        (UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []).compactMap { d in
            guard let p = d["path"] as? String, let t = d["date"] as? Date else { return nil }
            return Entry(path: p, date: t)
        }
    }

    static func note(_ path: String) {
        let list = [Entry(path: path, date: .now)] + all.filter { $0.path != path }
        UserDefaults.standard.set(list.prefix(10).map { ["path": $0.path, "date": $0.date] }, forKey: key)
    }
}

extension NSAlert {
    @MainActor static func show(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
