import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// The left column, on the clearest glass: sessions grouped by folder, newest first.
struct Sidebar: View {
    let daemon: Daemon
    let workspace: Workspace
    @State private var query = ""
    @Namespace private var ns

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s4) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search sessions", text: $query).textFieldStyle(.plain)
                }
                .loomText(.body)
                .padding(.leading, Space.s8)
                .padding(.trailing, Space.s12)
                .frame(height: Height.h28)
                .background(Color.primary.opacity(0.1), in: Capsule())
                Button { workspace.openFolder() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(GlyphButtonStyle())
                    .help("Open Folder… ⌘O")
                    .keyboardShortcut("o")
                    .accessibilityLabel("Open Folder")
            }
            .padding(.top, 52)  // the traffic lights sit above

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(daemon.folders.enumerated()), id: \.element.id) { i, folder in
                        Text(folder.name)
                            .loomText(.headline)
                            .lineLimit(1)
                            .padding(.horizontal, Space.s12)
                            .frame(height: Height.h28)
                            .padding(.top, i == 0 ? 0 : Space.s16)
                            .help(folder.path)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {  // the folder's overview
                                workspace.folder = folder.id
                                workspace.selected = Workspace.overview
                            }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHint("Shows every agent in \(folder.name)")
                        ForEach(sessions(in: folder)) { s in
                            SessionRow(session: s, selected: s.id == workspace.selected, ns: ns) {
                                NSApp.keyWindow?.makeFirstResponder(nil)  // leave the search field: keys go to the terminal
                                workspace.open(s.id)
                            }
                                .contextMenu { menu(for: s) }
                        }
                    }
                }
                .animation(Motion.follow.animation, value: workspace.selected)
            }
            .scrollIndicators(.never)
            .padding(.top, Space.s12)
        }
        .padding(.horizontal, Space.s8)
        .padding(.bottom, Space.s8)
    }

    private func sessions(in folder: Folder) -> [Session] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return daemon.sessions
            .filter { $0.folder == folder.id && !$0.archived && (q.isEmpty || $0.title.localizedCaseInsensitiveContains(q)) }
            .sorted { $0.active > $1.active }
    }

    @ViewBuilder private func menu(for s: Session) -> some View {
        if s.state != .ended {
            Button("End Session") { Task { await daemon.request(.endSession(id: s.id)) } }
        }
        Button("Archive") {
            workspace.close(s.id)
            Task { await daemon.request(.updateSession(id: s.id, archived: true)) }
        }
        Divider()
        Button("Delete", role: .destructive) {
            workspace.close(s.id)
            Task { await daemon.request(.deleteSession(id: s.id)) }
        }
    }
}

/// A session: what it is, and what it's doing. Selects on mouse down; the highlight follows (`motion.follow`).
struct SessionRow: View {
    let session: Session
    let selected: Bool
    let ns: Namespace.ID
    let pick: () -> Void

    var body: some View {
        HStack(spacing: Space.s8) {
            SessionGlyph(state: session.state)
            VStack(alignment: .leading, spacing: 0) {
                Text(session.title).loomText(.body).fontWeight(selected || session.state == .needsYou ? .semibold : .regular)
                Text(session.summary).loomText(.footnote)
                    .foregroundStyle(session.state == .needsYou ? AnyShapeStyle(Ink.ink.color) : AnyShapeStyle(.secondary))
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.s12)
        .frame(height: 42)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: Radius.smMax, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .matchedGeometryEffect(id: "selection", in: ns)
            }
        }
        .contentShape(Rectangle())
        .hoverFill(radius: Radius.smMax)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in if !selected { pick() } })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, pick)
    }
}

/// A session's state at a glance: a turning arc while it works, a mark when it needs you or is done.
struct SessionGlyph: View {
    let state: SessionState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    var body: some View {
        Group {
            switch state {
            case .starting, .working:
                ZStack {
                    Circle().stroke(.secondary.opacity(0.3), lineWidth: 1.5)
                    Circle().trim(from: 0, to: 0.28)
                        .stroke(.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(turning ? 360 : 0))
                }
                .padding(2)
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { turning = true }
                }
            case .needsYou:
                Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.ink.color)
            case .idle:
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            case .ended:
                Image(systemName: "stop.circle").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13))
        .frame(width: 16, height: 16)
        .accessibilityLabel(state.label)
    }
}
