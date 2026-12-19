// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import SwiftUI

@main
struct NightkiteApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var shortcuts: Shortcuts
    init() {
        SelfTest.runIfRequested()  // exits: a check of the build never touches your folder
        Moved.run()  // before anything reads a setting
        _shortcuts = State(initialValue: Shortcuts.shared)
    }

    /// Opens a new GitHub issue on the bug form, with Nightkite's and macOS's versions filled in. Nothing is sent from here:
    /// the person reads and submits it in their browser.
    static func reportProblem() {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var url = URLComponents(string: "https://github.com/Patels-Labs/nightkite/issues/new")!
        url.queryItems = [
            .init(name: "template", value: "bug_report.yml"),
            .init(name: "nightkite-version", value: version),
            .init(name: "macos-version", value: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
        ]
        if let u = url.url { NSWorkspace.shared.open(u) }
    }

    var body: some Scene {
        // One window. Closing it quits; sessions live on in loomd.
        Window("Nightkite", id: "main") {
            if Bench.latencyRequested {
                TerminalPane(session: nil).frame(minWidth: 480, minHeight: 280)
            } else {
                MainWindow()  // the accent comes from NightKit's controls (switches, the primary button), not a window-wide tint, which would fill every glass button
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandMenu("Agents") {
                Button("Next Agent That Needs You") { Workspace.inMain { Workspace.shared.nextNeedingYou(in: Daemon.shared.sessions) } }
                    .keyboardShortcut(.nextNeedingYou, in: shortcuts)
                Button("Command Palette…") { Workspace.inMain { Workspace.shared.paletteShown.toggle() } }
                    .keyboardShortcut(.palette, in: shortcuts)
                Button("Search All Sessions") { Workspace.inMain { Workspace.shared.open(Workspace.search) } }
                    .keyboardShortcut(.search, in: shortcuts)
                Button("Review Changes") { Workspace.inMain { Workspace.shared.open(Workspace.review) } }
                    .keyboardShortcut(.review, in: shortcuts)
                Divider()
                Button("All Agents in the Folder") { Workspace.inMain { Workspace.shared.selectTab(1) } }.keyboardShortcut("1")
                ForEach(2...9, id: \.self) { n in
                    Button("Tab \(n)") { Workspace.inMain { Workspace.shared.selectTab(n) } }.keyboardShortcut(KeyEquivalent(Character("\(n)")))
                }
            }
        }
        .defaultSize(width: 1360, height: 820)
        .commands {
            CommandGroup(replacing: .appSettings) { SettingsCommand() }
            CommandGroup(after: .appInfo) {
                if Updates.isConfigured { Button("Check for Updates…") { Updates.checkNow() } }
            }
            CommandGroup(before: .help) {
                Button("Welcome to Nightkite") { Welcome.shared.replay() }
                Button("Report a Problem…") { Self.reportProblem() }
            }
            // From the menu, so ⌘N works wherever the keyboard is (a terminal, a chat, the editor).
            CommandGroup(replacing: .newItem) {
                Button("New Agent…") {
                    Workspace.inMain {
                        // With no folder there's nowhere to start one: open a folder first.
                        if Daemon.shared.folders.isEmpty { Workspace.shared.openFolder() } else { Workspace.shared.newAgentShown.toggle() }
                    }
                }
                .keyboardShortcut(.newAgent, in: shortcuts)
                Button("Open Folder…") { Workspace.inMain { Workspace.shared.openFolder() } }
                    .keyboardShortcut(.openFolder, in: shortcuts)
            }
            // ⌘W closes the tab in front, not the window (closing the window quits).
            CommandGroup(replacing: .saveItem) {
                Button("Close Tab") {
                    guard NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") == true else { NSApp.keyWindow?.performClose(nil); return }
                    if let s = Workspace.shared.selected, s != Workspace.overview, !Welcome.shared.shown { Workspace.shared.close(s) }
                }
                .keyboardShortcut(.closeTab, in: shortcuts)
            }
        }
    }
}

/// Nightkite ▸ Settings… (⌘,), opening Nightkite's own Settings window.
private struct SettingsCommand: View {
    var body: some View {
        Button("Settings…") { SettingsView.show() }.keyboardShortcut(",")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Appearance.apply()
        AppIcon.apply()
        Notifier.shared.start()
        if Snapshot.path == nil, Snapshot.settings == nil, !CommandLine.arguments.contains("--self-test") { Updates.start() }
        // Closing the main window quits, even with Settings open: sessions live on in loomd.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                if window?.identifier?.rawValue.hasPrefix("main") == true { NSApp.terminate(nil) }
            }
        }
        Snapshot.runIfRequested()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Unsaved edits in file tabs: save them, drop them, or stay.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let dirty = FileDoc.unsaved
            guard !dirty.isEmpty else { return .terminateNow }
            let a = NSAlert()
            a.messageText = dirty.count == 1 ? "Save changes to “\(dirty[0].url.lastPathComponent)”?" : "Save changes to \(dirty.count) files?"
            a.informativeText = "Your changes are lost if you don’t save them."
            a.addButton(withTitle: dirty.count == 1 ? "Save" : "Save All")
            a.addButton(withTitle: "Don’t Save")
            a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn:
                for d in dirty {
                    do { try d.save() } catch {
                        NSAlert.show("Couldn’t save “\(d.url.lastPathComponent)”", error.localizedDescription)
                        return .terminateCancel
                    }
                }
                return .terminateNow
            case .alertSecondButtonReturn: return .terminateNow
            default: return .terminateCancel
            }
        }
    }
}
