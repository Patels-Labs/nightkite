import AppKit
import SwiftUI

@main
struct LoomApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    init() { SelfTest.runIfRequested() }

    var body: some Scene {
        // One window, one terminal for milestone 1. Closing it quits; the shell lives on in loomd.
        Window("Loom", id: "main") {
            TerminalPane()
                .frame(minWidth: 480, minHeight: 280)
        }
        .defaultSize(width: 1440, height: 900)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
