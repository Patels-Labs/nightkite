// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// One session: its chat or its terminal (the same session either way), with its name, its state and the
/// Chat/Terminal switch in the iPhone's own toolbar.
public struct SessionView: View {
    let remote: Remote
    let id: String
    @State private var failure: String?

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
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(s.title).font(P.headline).lineLimit(1)
                        Text(failure ?? remote.line(s)).font(P.foot).foregroundStyle(failure == nil ? P.secondary : P.removed).lineLimit(1)
                    }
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
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        } else {
            Text("This session is gone from your Mac.").font(P.sub).foregroundStyle(P.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(P.ground)
        }
    }
}
