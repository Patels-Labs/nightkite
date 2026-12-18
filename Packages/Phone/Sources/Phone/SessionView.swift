// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// One session: its chat or its terminal (the same session either way), with its name, its state and the
/// Chat/Terminal switch in the iPhone's own toolbar.
public struct SessionView: View {
    let remote: Remote
    let id: String
    @State private var failure: String?
    @State private var info = false

    public init(remote: Remote, id: String) {
        self.remote = remote
        self.id = id
    }

    public var body: some View {
        if let s = remote.session(id) {
            Group {
                if s.chat { ChatView(remote: remote, session: s) } else { TerminalPane(remote: remote, session: s) }
            }
            .animation(P.quick, value: s.chat)
            .toolbar {
                // Its title opens what's known about it: model, files it changed, End.
                ToolbarItem(placement: .principal) {
                    Button { info = true } label: {
                        VStack(spacing: 0) {
                            Text(s.title).font(P.headline).foregroundStyle(.primary).lineLimit(1)
                            Text(failure ?? remote.line(s)).font(P.foot).foregroundStyle(failure == nil ? P.secondary : P.removed).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the session’s details")
                }
                // Chat is Claude's; Codex and shells are terminals only.
                if s.agent == .claude {
                    ToolbarItem(placement: .primaryAction) {
                        Picker("Show as", selection: Binding(get: { s.chat }, set: { chat in
                            Task { failure = await remote.setView(s.id, chat: chat) }
                        })) {
                            Image(systemName: "bubble.left").accessibilityLabel("Chat").tag(true)
                            Image(systemName: "apple.terminal").accessibilityLabel("Terminal").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    // The switch is its own capsule: no toolbar glass round it as well.
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .sheet(isPresented: $info) {
                SessionInfoSheet(remote: remote, id: s.id) { info = false }
                    .presentationDetents([.medium, .large])
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            #endif
        } else {
            Gone(text: "This session is gone from your Mac.")
        }
    }
}
