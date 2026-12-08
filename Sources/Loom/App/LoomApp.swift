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
            }
        }
        .defaultSize(width: 1360, height: 820)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.shared.start()
        Snapshot.runIfRequested()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
