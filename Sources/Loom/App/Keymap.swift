import AppKit
import LoomKit
import SwiftUI

/// Loom's shortcuts, one table read by the menus and by Settings ▸ Shortcuts. A preset moves the few commands
/// another editor has its own habit for (its quick open, its source control) onto that editor's keys; the rest
/// stay Loom's own.
enum Keymap: String, CaseIterable, Identifiable {
    case loom = "Loom", vscode = "VS Code", jetbrains = "JetBrains", zed = "Zed"
    static let key = "keymap"
    var id: Self { self }

    static var current: Keymap { UserDefaults.standard.string(forKey: key).flatMap { Keymap(rawValue: $0) } ?? .loom }

    /// An editor the welcome found projects from, as a preset.
    init?(editor: String) {
        switch editor {
        case "VS Code", "VS Code Insiders", "Cursor", "Windsurf", "VSCodium": self = .vscode
        case "Zed": self = .zed
        case "IntelliJ IDEA", "IntelliJ IDEA CE", "PyCharm", "WebStorm", "GoLand", "CLion", "Rider", "RustRover", "PhpStorm", "RubyMine", "DataGrip":
            self = .jetbrains
        default: return nil
        }
    }

    /// The icon to show for it: that editor's own, when it's installed.
    var bundleID: String? {
        switch self {
        case .loom: nil
        case .vscode: "com.microsoft.VSCode"
        case .jetbrains: "com.jetbrains.intellij"
        case .zed: "dev.zed.Zed"
        }
    }

    enum Command: CaseIterable {
        case newAgent, palette, nextNeedingYou, search, review, closeTab, openFolder

        var title: String {
            switch self {
            case .newAgent: "New agent"
            case .palette: "Command palette"
            case .nextNeedingYou: "Next agent that needs you"
            case .search: "Search all sessions"
            case .review: "Review changes"
            case .closeTab: "Close tab"
            case .openFolder: "Open folder"
            }
        }
    }

    struct Keys: Equatable {
        let key: Character
        let modifiers: EventModifiers
        var shortcut: KeyboardShortcut { KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers) }
        /// As keycaps, in the order macOS menus show them.
        var caps: [String] {
            [(EventModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { modifiers.contains($0.0) }.map(\.1) + [String(key).uppercased()]
        }
    }

    func keys(_ c: Command) -> Keys {
        switch (c, self) {
        // Quick open: VS Code and Zed's ⌘P, JetBrains' Go to File.
        case (.palette, .vscode), (.palette, .zed): Keys(key: "p", modifiers: .command)
        case (.palette, .jetbrains): Keys(key: "o", modifiers: [.command, .shift])
        case (.palette, .loom): Keys(key: "k", modifiers: .command)
        // Source control: VS Code and Zed's ⌃⇧G, JetBrains' Commit window.
        case (.review, .vscode), (.review, .zed): Keys(key: "g", modifiers: [.control, .shift])
        case (.review, .jetbrains): Keys(key: "0", modifiers: .command)
        case (.review, .loom): Keys(key: "r", modifiers: [.command, .shift])
        case (.newAgent, _): Keys(key: "n", modifiers: .command)
        case (.nextNeedingYou, _): Keys(key: "j", modifiers: .command)
        case (.search, _): Keys(key: "f", modifiers: [.command, .shift])
        case (.closeTab, _): Keys(key: "w", modifiers: .command)
        case (.openFolder, _): Keys(key: "o", modifiers: .command)
        }
    }

    /// The commands this preset moves off Loom's own keys.
    var moved: [Command] { Command.allCases.filter { keys($0) != Keymap.loom.keys($0) } }
}

extension View {
    /// The current preset's shortcut for `command`.
    func keyboardShortcut(_ command: Keymap.Command, in keymap: Keymap) -> some View {
        keyboardShortcut(keymap.keys(command).shortcut)
    }
}
