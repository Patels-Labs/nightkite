// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// The overview tab: every session of a folder as a tile, two to a row, filling the stage (per the canvas).
/// A tile shows the end of its conversation or screen; one that needs you asks at its foot. Clicking opens it.
struct Overview: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder

    private var sessions: [Session] {
        daemon.sessions.filter { $0.folder == folder.id && !$0.archived }.sorted { $0.active > $1.active }
    }

    var body: some View {
        let list = sessions
        if list.isEmpty {
            VStack(spacing: Space.s12) {
                Text("No agents in \(folder.name) yet").nightText(.title)
                Text("Start one, and it shows here with everything else running in this folder.").nightText(.body).foregroundStyle(.secondary)
                Button("New Agent") {
                    workspace.newAgentFolder = folder.id
                    workspace.newAgentShown = true
                }
                .prominentButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                // One or two fill the height; more go two rows to a screen, then scroll.
                let room = geo.size.height - 88 - Space.s8
                let height = max(list.count > 2 ? (room - Space.s8) / 2 : room, 220)
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.s8), count: list.count > 1 ? 2 : 1), spacing: Space.s8) {
                        ForEach(list) { s in
                            Tile(session: s, daemon: daemon) { workspace.open(s.id) }.frame(height: height)
                        }
                    }
                    .padding(.horizontal, Space.s8)
                    .padding(.top, 88)  // under the toolbar and breadcrumb
                    .padding(.bottom, Space.s8)
                }
                .scrollIndicators(.never)
            }
        }
    }
}

private struct Tile: View {
    let session: Session
    let daemon: Daemon
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s8) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(session.title).fontWeight(.semibold)
                    Text(session.summary).nightText(.footnote)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Text(session.chat ? "Chat" : "Terminal").nightText(.footnote)
            }
            .padding(.leading, Space.s16)
            .padding(.trailing, Space.s12)
            .frame(height: 42)
            Group {
                if session.chat {
                    ChatPreview(session: session, daemon: daemon)
                } else if session.terminal == nil {
                    Text(session.agent == .shell ? "Ended. Open it to start a new shell here." : "Ended. Open it to resume.").nightText(.footnote)
                } else {
                    TerminalPreview(terminal: session.terminal, daemon: daemon)
                }
            }
            .padding(.horizontal, Space.s16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            if session.state == .needsYou {
                AskBar(session: session, daemon: daemon, open: open)
                    .transition(.opacity.combined(with: .offset(y: 8)))
            }
        }
        .nightText(.body)
        .background(Surface.tile)
        .clipShape(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
        .onTapGesture(perform: open)
        .animation(Motion.smooth.animation, value: session.state)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.title), \(session.summary)")
        .accessibilityAction(named: "Open", open)
    }
}

/// The end of a chat: its last few things said, in the chat's own type.
private struct ChatPreview: View {
    let session: Session
    let daemon: Daemon

    var body: some View {
        let lines = Array(Self.lines(Block.from(daemon.chats[session.id] ?? []), working: session.state == .working).suffix(3))
        VStack(alignment: .leading, spacing: Space.s8) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Line(text: line.text, quiet: line.quiet)
            }
        }
        .onAppear { daemon.follow(session.id) }
        .onDisappear { daemon.unfollow(session.id) }
    }

    /// Its own view, so a line that hasn't changed isn't parsed again for every word of the next.
    private struct Line: View {
        let text: String
        let quiet: Bool

        var body: some View {
            LinkText(text: quiet ? AttributedString(text) : inlineMarkdown(text)).foregroundStyle(quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)).lineSpacing(4)
        }
    }

    static func lines(_ blocks: [Block], working: Bool) -> [(text: String, quiet: Bool)] {
        blocks.enumerated().compactMap { i, b in
            switch b.kind {
            case let .user(t, _, _): (t, true)
            case let .text(t): (t, false)
            case let .ask(_, tool, _, arg): ("Waiting for you to allow: \(arg.isEmpty ? tool : arg)", false)
            case let .tools(run) where working && i == blocks.count - 1:
                run.last.map { (Block.doing($0), true) }
            default: nil
            }
        }
    }
}

/// The end of a terminal's screen, as text, refreshed every second while it shows.
private struct TerminalPreview: View {
    let terminal: UInt32?
    let daemon: Daemon

    var body: some View {
        let lines = terminal.flatMap { daemon.peeks[$0] } ?? []
        VStack(alignment: .leading, spacing: 0) {
            // A line each, cut at the tile's edge like a terminal, never wrapped.
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).lineLimit(1).truncationMode(.tail).frame(height: 18, alignment: .leading)
            }
            .font(.system(size: 12, design: .monospaced))
        }
        // The latest lines sit at the bottom; what doesn't fit is cut from the top.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(.bottom, Space.s8)
        .task(id: terminal) {
            guard let terminal else { return }
            while !Task.isCancelled {
                daemon.peek(terminal)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// A question at a tile's foot. A chat's permission is answered here; a terminal's is answered in the terminal.
private struct AskBar: View {
    let session: Session
    let daemon: Daemon
    let open: () -> Void
    /// The request being answered, so a second click doesn't answer it again.
    @State private var answering: String?

    var body: some View {
        let ask = Block.from(daemon.chats[session.id] ?? []).last { if case .ask = $0.kind { true } else { false } }
        HStack(spacing: Space.s8) {
            VStack(alignment: .leading, spacing: 0) {
                if case let .ask(_, _, title, arg) = ask?.kind {
                    Text(arg.isEmpty ? title : arg).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Text(title).nightText(.footnote).lineLimit(1)
                } else {
                    Text(session.detail.isEmpty ? "\(session.agentName) needs you" : session.detail).fontWeight(.semibold).lineLimit(1)
                    Text(session.chat ? "Open it to answer" : "Answer it in the terminal").nightText(.footnote)
                }
            }
            Spacer(minLength: 0)
            if case let .ask(request, _, title, arg) = ask?.kind {
                Group {
                    Button("Deny") { answer(request, false) }.quietButton()
                        .accessibilityLabel("Deny \(arg.isEmpty ? title : arg), in \(session.title)")
                    Button("Allow") { answer(request, true) }.prominentButton()
                        .accessibilityLabel("Allow \(arg.isEmpty ? title : arg), in \(session.title)")
                }
                .disabled(answering == request)
            } else {
                Button("Open", action: open).prominentButton()
                    .accessibilityLabel("Open \(session.title)")
            }
        }
        .padding(EdgeInsets(top: Space.s8, leading: Space.s16, bottom: Space.s8, trailing: Space.s8))
        .frame(minHeight: Height.h44)
        .glassEffect(.regular, in: Rectangle())
    }

    private func answer(_ request: String, _ allow: Bool) {
        answering = request
        Task {
            if case .error = await daemon.request(.chatAnswer(session: session.id, request: request, allow: allow)) { answering = nil }
        }
    }
}
