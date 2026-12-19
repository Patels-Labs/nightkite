// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// The left column, on the clearest glass: sessions grouped by folder, newest first.
struct Sidebar: View {
    let daemon: Daemon
    let workspace: Workspace
    @State private var renaming: Session?
    @State private var newTitle = ""
    @Namespace private var ns

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s4) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search sessions", text: Binding(get: { workspace.query }, set: { workspace.query = $0 }))
                        .textFieldStyle(.plain)
                        .onSubmit { workspace.open(Workspace.search) }
                }
                .nightText(.body)
                .quietField()
                Button { workspace.openFolder() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(GlyphButtonStyle())
                    .help("Open Folder… \(Shortcuts.shared.keys(.openFolder).caps.joined())")
                    .accessibilityLabel("Open Folder")
            }
            .padding(.top, 52)  // the traffic lights sit above

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(daemon.folders.enumerated()), id: \.element.id) { i, folder in
                        HStack(spacing: Space.s8) {
                            Text(folder.name)
                                .nightText(.headline)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            // Moved or renamed since it was opened: point Nightkite at it again, sessions and all.
                            if !FileManager.default.fileExists(atPath: folder.path) {
                                Button("Locate…") { Recovery.locate(folder) }
                                    .quietButton(small: true)
                                    .font(.system(size: 11))
                                    .help("\(folder.path) isn’t there any more")
                                    .accessibilityLabel("Locate \(folder.name)")
                            }
                        }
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
                            .accessibilityAction {
                                workspace.folder = folder.id
                                workspace.selected = Workspace.overview
                            }
                            .contextMenu {
                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)]) }
                                Divider()
                                Button("Remove Folder…") { workspace.removeFolder(folder) }
                            }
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
                let archived = daemon.sessions.count(where: \.archived)
                if archived > 0 { archiveRow(archived) }
            }
            .scrollIndicators(.never)
            .padding(.top, Space.s12)
            UsageMeters(limits: daemon.limits)
                .padding(.top, Space.s8)
            RelayRow(daemon: daemon)
        }
        .padding(.horizontal, Space.s8)
        .padding(.bottom, Space.s8)
        .onChange(of: workspace.query) { _, q in
            // Typing searches every session, in the search tab.
            if !q.trimmingCharacters(in: .whitespaces).isEmpty, workspace.selected != Workspace.search { workspace.open(Workspace.search) }
        }
        .alert("Rename Session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { s in
            TextField("Title", text: $newTitle)
            Button("Rename") {
                let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await daemon.request(.updateSession(id: s.id, title: title)) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func archiveRow(_ count: Int) -> some View {
        let on = workspace.selected == Workspace.archive
        return HStack(spacing: Space.s8) {
            Image(systemName: "archivebox").foregroundStyle(on ? AnyShapeStyle(Ink.ink.color) : AnyShapeStyle(.primary)).frame(width: 16)
            Text("Archived")
            Spacer(minLength: 0)
            Text("\(count)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
        .nightText(.body)
        .padding(.horizontal, Space.s12)
        .frame(height: 34)
        .background(on ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: Radius.smMax, style: .continuous))
        .contentShape(Rectangle())
        .hoverFill(radius: Radius.smMax)
        .onTapGesture { workspace.open(Workspace.archive) }
        .padding(.top, Space.s16)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Archived, \(count) sessions")
        .accessibilityAction(.default) { workspace.open(Workspace.archive) }
    }

    private func sessions(in folder: Folder) -> [Session] {
        daemon.sessions.filter { $0.folder == folder.id && !$0.archived }.sorted { $0.active > $1.active }
    }

    @ViewBuilder private func menu(for s: Session) -> some View {
        Button("Rename…") {
            newTitle = s.title
            renaming = s
        }
        Divider()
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
            SessionGlyph(state: session.state).accessibilityHidden(true)  // the summary says it
            VStack(alignment: .leading, spacing: 0) {
                Text(session.title).nightText(.body).fontWeight(selected || session.state == .needsYou ? .semibold : .regular)
                Text(session.summary).nightText(.footnote)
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
