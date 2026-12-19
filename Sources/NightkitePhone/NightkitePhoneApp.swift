// SPDX-License-Identifier: Apache-2.0
import Phone
import Shuttle
import SwiftUI

/// Nightkite on iPhone: your Mac's agents, over Relay. Pair once; then Agents, Folders, Mac and Search.
@main
struct NightkitePhoneApp: App {
    @State private var paired = Paired()

    var body: some Scene {
        WindowGroup {
            Root(paired: paired)
                // A pairing link opened from elsewhere (the Mac's code, read by the Camera app).
                .onOpenURL { url in 
                    guard url.absoluteString.hasPrefix("nightkite://pair") else { return }
                    if paired.remote?.isDemo == true { paired.forget() }
                    if paired.remote == nil { paired.pair(url.absoluteString) }
                }
        }
    }
}

private struct Root: View {
    let paired: Paired
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The opening, on every cold launch; the app (and its link to the Mac) gets going beneath it.
    @State private var opening = true

    var body: some View {
        ZStack {
            if let remote = paired.remote {
                NightkiteTabs(remote: remote, forget: paired.forget)
                    // Connected while it's in front; a socket isn't trusted across a suspension.
                    .onChange(of: phase, initial: true) { _, now in
                        if now == .active { remote.start() } else if now == .background { remote.stop() }
                    }
            } else {
                PairView(step: paired.pairing, failure: paired.failure, camera: {
                    Scanner { code in paired.pair(code) }
                }, paste: {
                    paired.pair(UIPasteboard.general.string ?? "")
                }, cancel: paired.cancelPairing, done: paired.finish, demo: paired.tryDemo)
            }
            if opening, Opening.plays(reduceMotion: reduceMotion) {
                OpeningOverlay { opening = false }
            }
        }
    }
}
