// SPDX-License-Identifier: Apache-2.0
import AppKit
import Sparkle

/// Updates, with Sparkle, as Glint and Cubby do it: a daily check, Nightkite › Check for Updates…, and a switch in Settings.
/// A build without a public key (`SPARKLE_PUBLIC_KEY` in project.yml) never checks, and shows none of it.
///
/// Installing an update relaunches Nightkite; its new nightd takes over the running terminals (`--takeover`), so agents keep
/// going. Chats pick up their conversation on the next message.
@MainActor
enum Updates {
    static let isConfigured = !(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").isEmpty
    private static var controller: SPUStandardUpdaterController?

    static func start() {
        guard isConfigured, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    static func checkNow() {
        NSApp.activate()
        controller?.updater.checkForUpdates()
    }

    static var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }
}
