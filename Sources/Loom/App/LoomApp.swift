import AppKit
import SwiftUI

@main
struct LoomApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var shortcuts = Shortcuts.shared
    init() { SelfTest.runIfRequested() }

    var body: some Scene {
        // One window. Closing it quits; sessions live on in loomd.
        Window("Loom", id: "main") {
            if Bench.latencyRequested {
                TerminalPane(session: nil).frame(minWidth: 480, minHeight: 280)
            } else {
                MainWindow()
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
            CommandGroup(before: .help) {
                Button("Welcome to Loom") { Welcome.shared.replay() }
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

/// Loom ▸ Settings… (⌘,), opening Loom's own Settings window.
private struct SettingsCommand: View {
    var body: some View {
        Button("Settings…") { SettingsView.show() }.keyboardShortcut(",")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appearance: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Appearance.apply()  // and the Dock's icon
        // A chosen icon is drawn light or dark as the app is; under Auto that changes with the Mac.
        appearance = NSApp.observe(\.effectiveAppearance) { _, _ in DispatchQueue.main.async { AppIcon.apply() } }
        Notifier.shared.start()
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
