// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import SwiftUI

/// Nightkite's shortcuts, one table read by the menus and by Settings ▸ Shortcuts. A preset moves the few commands
/// another editor has its own habit for (its quick open, its source control) onto that editor's keys; the rest
/// stay Nightkite's own.
enum Keymap: String, CaseIterable, Identifiable {
    case nightkite = "Nightkite", vscode = "VS Code", jetbrains = "JetBrains", zed = "Zed"
    static let key = "keymap"
    var id: Self { self }

    /// The icon to show for it: that editor's own, when it's installed.
    var bundleID: String? {
        switch self {
        case .nightkite: nil
        case .vscode: "com.microsoft.VSCode"
        case .jetbrains: "com.jetbrains.intellij"
        case .zed: "dev.zed.Zed"
        }
    }

    enum Command: String, CaseIterable {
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
                .filter { modifiers.contains($0.0) }.map(\.1) + [Self.arrows[key] ?? String(key).uppercased()]
        }

        private static let arrows: [Character: String] = [
            KeyEquivalent.upArrow.character: "↑", KeyEquivalent.downArrow.character: "↓",
            KeyEquivalent.leftArrow.character: "←", KeyEquivalent.rightArrow.character: "→",
        ]

        /// What a key press would make, or nil: it needs ⌘, ⌃ or ⌥, and a letter, digit, punctuation or arrow.
        init?(event e: NSEvent) {
            let flags = e.modifierFlags
            var m: EventModifiers = []
            if flags.contains(.command) { m.insert(.command) }
            if flags.contains(.control) { m.insert(.control) }
            if flags.contains(.option) { m.insert(.option) }
            guard !m.isEmpty, let c = e.characters(byApplyingModifiers: [])?.lowercased().first else { return nil }
            if flags.contains(.shift) { m.insert(.shift) }
            guard Self.arrows[c] != nil || (c.isASCII && (c.isLetter || c.isNumber || c.isPunctuation || c.isSymbol)) else { return nil }
            self.init(key: c, modifiers: m)
        }

        init(key: Character, modifiers: EventModifiers) { (self.key, self.modifiers) = (key, modifiers) }

        /// Stored as "<modifier bits>:<key>".
        var saved: String { "\(modifiers.rawValue):\(key)" }
        init?(saved: String) {
            guard let colon = saved.firstIndex(of: ":"), let bits = Int(saved[..<colon]),
                  let c = saved[saved.index(after: colon)...].first else { return nil }
            self.init(key: c, modifiers: EventModifiers(rawValue: bits))
        }

        /// Keys Nightkite or macOS keep for themselves: tabs, Settings, Allow, and the system's own.
        static let fixed: [Keys] = (1...9).map { Keys(key: Character("\($0)"), modifiers: .command) }
            + [",", "\r", "q", "h", "m", "c", "v", "x", "a", "z", "`"].map { Keys(key: Character($0), modifiers: .command) }
            + [Keys(key: "z", modifiers: [.command, .shift]), Keys(key: "h", modifiers: [.command, .option])]
    }

    func keys(_ c: Command) -> Keys {
        switch (c, self) {
        // Quick open: VS Code and Zed's ⌘P, JetBrains' Go to File.
        case (.palette, .vscode), (.palette, .zed): Keys(key: "p", modifiers: .command)
        case (.palette, .jetbrains): Keys(key: "o", modifiers: [.command, .shift])
        case (.palette, .nightkite): Keys(key: "k", modifiers: .command)
        // Source control: VS Code and Zed's ⌃⇧G, JetBrains' Commit window.
        case (.review, .vscode), (.review, .zed): Keys(key: "g", modifiers: [.control, .shift])
        case (.review, .jetbrains): Keys(key: "0", modifiers: .command)
        case (.review, .nightkite): Keys(key: "r", modifiers: [.command, .shift])
        case (.newAgent, _): Keys(key: "n", modifiers: .command)
        case (.nextNeedingYou, _): Keys(key: "j", modifiers: .command)
        case (.search, _): Keys(key: "f", modifiers: [.command, .shift])
        case (.closeTab, _): Keys(key: "w", modifiers: .command)
        case (.openFolder, _): Keys(key: "o", modifiers: .command)
        }
    }

    /// The commands this preset moves off Nightkite's own keys.
    var moved: [Command] { Command.allCases.filter { keys($0) != Keymap.nightkite.keys($0) } }
}

/// The shortcuts in use: a preset (none until you pick one, which means Nightkite's own), and any you've recorded
/// over it. Everything that shows or binds a shortcut reads `keys(_:)`.
@MainActor @Observable
final class Shortcuts {
    static let shared = Shortcuts()
    private static let overridesKey = "shortcuts"

    var preset: Keymap? {
        didSet {
            UserDefaults.standard.set(preset?.rawValue, forKey: Keymap.key)
            // Recorded keys stay, unless the new preset now gives them to another command or to this one anyway.
            let kept = Self.reconciled(overrides, preset: preset)
            if kept != overrides { overrides = kept }
        }
    }
    private(set) var overrides: [Keymap.Command: Keymap.Keys] {
        didSet { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: overrides.map { ($0.rawValue, $1.saved) }), forKey: Self.overridesKey) }
    }

    private init() {
        preset = UserDefaults.standard.string(forKey: Keymap.key).flatMap(Keymap.init(rawValue:))
        let saved = UserDefaults.standard.dictionary(forKey: Self.overridesKey) as? [String: String] ?? [:]
        overrides = Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in Keymap.Command(rawValue: k).flatMap { c in Keymap.Keys(saved: v).map { (c, $0) } } })
    }

    func keys(_ c: Keymap.Command) -> Keymap.Keys { Self.keys(c, preset: preset, overrides: overrides) }

    nonisolated static func keys(_ c: Keymap.Command, preset: Keymap?, overrides: [Keymap.Command: Keymap.Keys]) -> Keymap.Keys {
        overrides[c] ?? (preset ?? .nightkite).keys(c)
    }

    /// Records `keys` for `c`; false if another command or the system already has them.
    @discardableResult func set(_ keys: Keymap.Keys, for c: Keymap.Command) -> Bool {
        guard Self.free(keys, for: c, preset: preset, overrides: overrides) else { return false }
        overrides[c] = keys == (preset ?? .nightkite).keys(c) ? nil : keys
        return true
    }

    /// Back to the preset's keys; false if another command has taken them meanwhile (then it stays as it is).
    @discardableResult func reset(_ c: Keymap.Command) -> Bool {
        guard overrides[c] != nil else { return true }
        guard Self.free((preset ?? .nightkite).keys(c), for: c, preset: preset, overrides: overrides) else { return false }
        overrides[c] = nil
        return true
    }

    nonisolated static func reconciled(_ overrides: [Keymap.Command: Keymap.Keys], preset: Keymap?) -> [Keymap.Command: Keymap.Keys] {
        var kept = overrides.filter { c, k in k != (preset ?? .nightkite).keys(c) }
        // Dropping one puts its command back on the preset's key, which may clash with another: until none do.
        while let (c, _) = kept.first(where: { c, k in
            Keymap.Command.allCases.contains { $0 != c && kept[$0] == nil && (preset ?? .nightkite).keys($0) == k }
        }) { kept[c] = nil }
        return kept
    }

    nonisolated static func free(_ keys: Keymap.Keys, for c: Keymap.Command, preset: Keymap?, overrides: [Keymap.Command: Keymap.Keys]) -> Bool {
        !Keymap.Keys.fixed.contains(keys) && !Keymap.Command.allCases.contains { $0 != c && Self.keys($0, preset: preset, overrides: overrides) == keys }
    }
}

extension View {
    /// The shortcut in use for `command`.
    func keyboardShortcut(_ command: Keymap.Command, in shortcuts: Shortcuts) -> some View {
        keyboardShortcut(shortcuts.keys(command).shortcut)
    }
}
