// SPDX-License-Identifier: Apache-2.0
import Phone
import Shuttle
import SwiftUI

/// Loom on iPhone: a window onto your Mac's agents, over Relay. Pair once; then Agents, chats and terminals.
@main
struct LoomPhoneApp: App {
    @State private var paired = Paired()

    var body: some Scene {
        WindowGroup {
            Root(paired: paired)
                // A pairing link opened from elsewhere (the Mac's code, read by the Camera app).
                .onOpenURL { url in if paired.remote == nil { paired.pair(url.absoluteString) } }
        }
    }
}

private struct Root: View {
    let paired: Paired
    @Environment(\.scenePhase) private var phase
    @State private var path: [String] = []
    @State private var newAgent = false

    var body: some View {
        if let remote = paired.remote {
            NavigationStack(path: $path) {
                AgentsView(remote: remote, open: { path.append($0.id) }, newAgent: { newAgent = true }, pairAgain: paired.forget)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: String.self) { SessionView(remote: remote, id: $0) }
            }
            .sheet(isPresented: $newAgent) {
                NewAgentSheet(remote: remote, started: { s in
                    newAgent = false
                    path.append(s.id)
                }, cancel: { newAgent = false })
                .presentationDetents([.large])
            }
            // Connected while it's in front; a socket isn't trusted across a suspension.
            .onChange(of: phase, initial: true) { _, now in
                if now == .active { remote.start() } else if now == .background { remote.stop() }
            }
        } else {
            PairView(step: paired.pairing, failure: paired.failure, camera: {
                Scanner { code in paired.pair(code) }
            }, paste: {
                paired.pair(UIPasteboard.general.string ?? "")
            }, cancel: paired.cancelPairing, done: paired.finish)
        }
    }
}
