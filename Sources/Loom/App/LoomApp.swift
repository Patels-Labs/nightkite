import AppKit
import SwiftUI

@main
struct LoomApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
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
                Button("Next Agent That Needs You") { Workspace.shared.nextNeedingYou(in: Daemon.shared.sessions) }
                    .keyboardShortcut("j")
                Button("Command Palette…") { Workspace.inMain { Workspace.shared.paletteShown.toggle() } }
                    .keyboardShortcut("k")
                Button("Search All Sessions") { Workspace.inMain { Workspace.shared.open(Workspace.search) } }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Review Changes") { Workspace.inMain { Workspace.shared.open(Workspace.review) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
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
        }

        Window("Settings", id: "settings") {
            SettingsView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }
}

/// Loom ▸ Settings… (⌘,), opening Loom's own Settings window.
private struct SettingsCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Settings…") { openWindow(id: "settings") }.keyboardShortcut(",")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Appearance.apply()
        AppIcon.apply()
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
}
