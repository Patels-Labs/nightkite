import LoomKit
import Shuttle
import SwiftUI

/// The main window: sessions on the left (glass), the session in front on a solid surface, tabs floating above it.
struct MainWindow: View {
    @State private var daemon = Daemon.shared
    @State private var workspace = Workspace.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(daemon: daemon, workspace: workspace)
                .frame(width: 240)
            ZStack(alignment: .top) {
                Surface.content
                stage
                if !daemon.folders.isEmpty { Toolbar(daemon: daemon, workspace: workspace) }
                if workspace.paletteShown {
                    CommandPalette(daemon: daemon, workspace: workspace)
                        .transition(.scale(scale: Scale.appear, anchor: .top).combined(with: .opacity))
                }
            }
            if let folder = filesFolder {
                FilesPanel(daemon: daemon, folder: folder).frame(width: 240)
            }
        }
        .background(WindowGlass())
        .ignoresSafeArea()
        .animation(Motion.snap.animation, value: workspace.paletteShown)
        .frame(minWidth: 1120, minHeight: 520)
        .task {
            if Snapshot.settings != nil { openWindow(id: "settings") }
            if Snapshot.palette != nil { workspace.paletteShown = true }
            await daemon.start()
        }
        .onChange(of: front?.folder) { if let f = front?.folder { workspace.folder = f } }
        .onChange(of: daemon.folders) { if daemon.loaded, !daemon.folders.contains(where: { $0.id == workspace.folder }) { workspace.folder = daemon.folders.first?.id } }
        .onChange(of: daemon.sessions) {
            Notifier.shared.badge(daemon.sessions)
            if daemon.loaded { workspace.prune(to: daemon.sessions) }
        }
        .background {
            // ⌘N with no folder yet: there's nowhere to start an agent, so open one first.
            if daemon.folders.isEmpty { Button("") { workspace.openFolder() }.keyboardShortcut("n").hidden() }
        }
    }

    @ViewBuilder private var stage: some View {
        if workspace.selected == Workspace.overview, let folder = overviewFolder {
            Overview(daemon: daemon, workspace: workspace, folder: folder)
        } else if workspace.selected == Workspace.search {
            SearchView(daemon: daemon, workspace: workspace)
        } else if workspace.selected == Workspace.archive {
            ArchiveView(daemon: daemon, workspace: workspace)
        } else if workspace.selected == Workspace.review, let folder = overviewFolder {
            ReviewView(daemon: daemon, workspace: workspace, folder: folder).id(folder.id)
        } else if let (f, path) = workspace.selected.flatMap(Workspace.parseFile), let folder = daemon.folders.first(where: { $0.id == f }) {
            FileView(daemon: daemon, workspace: workspace, folder: folder, path: path).id(workspace.selected)
        } else if let s = front, s.chat {
            ChatPane(session: s, daemon: daemon, folder: daemon.folders.first { $0.id == s.folder })
                .id(s.id)
            if s.state == .ended, s.detail == Daemon.notFound { EndedBar(session: s, daemon: daemon) }
        } else if let s = front {
            TerminalPane(session: s.id, terminal: s.terminal, connection: daemon.connection)
                .id(s.id)
                .padding(EdgeInsets(top: 84, leading: Space.s12, bottom: Space.s12, trailing: Space.s12))
            if s.state == .ended { EndedBar(session: s, daemon: daemon) }
        } else if daemon.connected && daemon.folders.isEmpty {
            EmptyState()
        } else if daemon.connected {
            VStack(spacing: Space.s12) {
                Text("No session open").loomText(.title)
                Text("Pick one on the left, or start a new agent.").loomText(.body).foregroundStyle(.secondary)
                Button("New Agent") { workspace.newAgentShown = true }.buttonStyle(ProminentButtonStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The Files panel answers the session in front; with none, the overview's folder.
    private var filesFolder: Folder? {
        daemon.folders.first { $0.id == front?.folder } ?? overviewFolder
    }

    private var overviewFolder: Folder? {
        daemon.folders.first { $0.id == workspace.folder } ?? daemon.folders.first
    }

    private var front: Session? {
        guard let id = workspace.selected else { return nil }
        return daemon.sessions.first { $0.id == id }
    }
}

/// Tabs on the left; New Agent on the right. Under them, where you are.
private struct Toolbar: View {
    let daemon: Daemon
    let workspace: Workspace

    private func tab(_ id: String) -> CapsuleTab<String>? {
        switch id {
        case Workspace.search:
            let q = workspace.searchKey.query
            return CapsuleTab(id: id, symbol: "magnifyingglass", title: q.isEmpty ? "Search" : q.count > 24 ? q.prefix(23) + "…" : q)
        case Workspace.archive:
            return CapsuleTab(id: id, symbol: "archivebox", title: "Archived")
        case Workspace.review:
            return CapsuleTab(id: id, symbol: "plusminus", title: "Changes")
        case _ where id.hasPrefix("f:"):
            guard let (f, path) = Workspace.parseFile(id), let folder = daemon.folders.first(where: { $0.id == f }) else { return nil }
            let dirty = FileDoc.existing(URL(fileURLWithPath: folder.path).appending(path: path))?.dirty == true
            return CapsuleTab(id: id, symbol: FileView.kind(path) == .notebook ? "book.pages" : "doc.text", title: (path as NSString).lastPathComponent, note: dirty ? "edited" : nil)
        default:
            return daemon.sessions.first { $0.id == id }.map { CapsuleTab(id: $0.id, symbol: $0.agent.symbol, title: $0.title, note: $0.state == .needsYou ? "needs you" : nil) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            HStack(spacing: Space.s8) {
                let folder = daemon.folders.first { $0.id == workspace.folder } ?? daemon.folders.first
                let overview = CapsuleTab(id: Workspace.overview, symbol: "square.grid.2x2", title: "", closable: false,
                                          accessibilityLabel: "All agents in \(folder?.name ?? "the folder")")
                Group {
                    CapsuleTabs([overview] + workspace.tabs.compactMap { tab($0) },
                                selection: Binding(get: { workspace.selected }, set: { workspace.selected = $0 }),
                                onClose: { workspace.close($0) })
                }
                Spacer(minLength: 0)
                NewAgentButton(daemon: daemon, workspace: workspace)
            }
            .frame(height: Height.h36)
            .padding(.horizontal, Space.s8)
            .padding(.top, Space.s8)
            Breadcrumb(daemon: daemon, workspace: workspace)
                .padding(.horizontal, Space.s12)
        }
    }
}

private struct Breadcrumb: View {
    let daemon: Daemon
    let workspace: Workspace
    /// An error from switching views, and which session it's about.
    @State private var failure: (session: String, message: String)?

    /// Chat or Terminal: the same session, restarted in the other view (only between turns).
    private func viewSwitch(_ s: Session) -> some View {
        Picker("Session view", selection: Binding(get: { s.chat }, set: { chat in
            Task {
                if case let .error(message) = await daemon.request(.setView(session: s.id, chat: chat)) {
                    failure = (s.id, message)
                    try? await Task.sleep(for: .seconds(4))
                    if failure?.message == message { failure = nil }
                }
            }
        })) {
            Text("Chat").tag(true)
            Text("Terminal").tag(false)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .disabled(s.state != .idle && s.state != .ended)
        .help(s.state == .idle || s.state == .ended ? "Switch between chat and terminal" : "Switch once Claude is done")
    }

    var body: some View {
        HStack(spacing: Space.s4) {
            if workspace.selected == Workspace.overview, let f = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first {
                let n = daemon.sessions.count { $0.folder == f.id && !$0.archived }
                Text(f.name).fontWeight(.semibold).padding(.horizontal, 6).help(f.path)
                Text([daemon.files[f.id]?.branch, n == 1 ? "1 agent" : "\(n) agents"].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                Spacer(minLength: Space.s8)
                let changed = daemon.files[f.id]?.tree.entries.count { !$0.dir && $0.status != nil } ?? 0
                if changed > 0 {
                    Button(changed == 1 ? "Review 1 Change" : "Review \(changed) Changes") { workspace.open(Workspace.review) }
                        .buttonStyle(QuietCapsuleButtonStyle.small)
                }
            } else if workspace.selected == Workspace.review, let f = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first {
                let changed = daemon.files[f.id]?.tree.entries.count { !$0.dir && $0.status != nil } ?? 0
                Text(f.name).foregroundStyle(.secondary).padding(.horizontal, 6).help(f.path)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                Text("Changes").fontWeight(.semibold).padding(.horizontal, 6)
                Text([daemon.files[f.id]?.branch, changed == 1 ? "1 changed file" : "\(changed) changed files"].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
            } else if workspace.selected == Workspace.search {
                Text("All sessions").foregroundStyle(.secondary).padding(.horizontal, 6)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                let key = workspace.searchKey
                Text("“\(key.query)”").fontWeight(.semibold).truncationMode(.middle).padding(.horizontal, 6)
                if let found = daemon.found, found.key == key, !key.query.isEmpty {
                    let n = found.hits.count { h in daemon.sessions.contains { $0.id == h.session } }
                    Text(n == 1 ? "1 result" : "\(n) results").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                }
            } else if let id = workspace.selected, let (f, path) = Workspace.parseFile(id), let folder = daemon.folders.first(where: { $0.id == f }) {
                Text(folder.name).foregroundStyle(.secondary).padding(.horizontal, 6).help(folder.path)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                Text(path).fontWeight(.semibold).truncationMode(.head).padding(.horizontal, 6)
                if let by = daemon.files[f]?.tree.entries.first(where: { $0.path == path })?.by.last, let s = daemon.sessions.first(where: { $0.id == by }) {
                    Text("changed by \(s.title)").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                }
                Spacer(minLength: Space.s8)
                if FileView.kind(path) == .markdown {
                    Picker("Markdown view", selection: Binding(get: { workspace.markdownModes[id] ?? .split }, set: { workspace.markdownModes[id] = $0 })) {
                        ForEach(Workspace.MarkdownMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            } else if workspace.selected == Workspace.archive {
                let n = daemon.sessions.count(where: \.archived)
                Text("Archived").fontWeight(.semibold).padding(.horizontal, 6)
                Text(n == 1 ? "1 session" : "\(n) sessions").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
            } else if let s = daemon.sessions.first(where: { $0.id == workspace.selected }) {
                let folder = daemon.folders.first { $0.id == s.folder }
                Text(folder?.name ?? "").foregroundStyle(.secondary).padding(.horizontal, 6).help(folder?.path ?? "")
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Image(systemName: s.agent.symbol).foregroundStyle(.secondary)
                    Text(s.title).fontWeight(.semibold)
                }
                .padding(.horizontal, 6)
                let error = failure?.session == s.id ? failure?.message : nil
                Text(error ?? s.summary).font(.system(size: 12)).foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .padding(.leading, Space.s4)
                    .id(error ?? s.summary)
                    .transition(.opacity)
                Spacer(minLength: Space.s8)
                if s.agent == .claude { viewSwitch(s) }
            }
            if daemon.restarted != nil {
                // The overview and a session's crumbs end in a spacer already.
                if workspace.selected != Workspace.overview, !daemon.sessions.contains(where: { $0.id == workspace.selected }) { Spacer(minLength: Space.s8) }
                RestartNote(daemon: daemon)
            }
        }
        .loomText(.body)
        .lineLimit(1)
        .frame(height: Height.h28)
        .animation(Motion.quick.animation, value: workspace.selected)
    }
}

/// Loom's core (loomd) restarted while the app ran: say so, and what it did to the agents, for a minute.
private struct RestartNote: View {
    let daemon: Daemon
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Sessions don't survive a restart yet (no per-agent holders): it ends them, and they're resumable.
        let stopped = daemon.sessions.count { $0.detail == "Loom’s core restarted" && !$0.archived }
        HStack(spacing: Space.s8) {
            Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
            Text("Loom’s core restarted.")
            Text(stopped == 0 ? "No agents were running." : stopped == 1 ? "1 agent stopped; resume it from its tab." : "\(stopped) agents stopped; resume them from their tabs.")
                .foregroundStyle(.secondary)
            Button("Details") {
                Workspace.shared.settingsPage = "About/Made for Loom"
                openWindow(id: "settings")
                daemon.restarted = nil
            }
            .buttonStyle(QuietCapsuleButtonStyle.small)
        }
        .font(.system(size: 12))
        .transition(.opacity)
        .task(id: daemon.restarted) {
            guard (try? await Task.sleep(for: .seconds(60))) != nil else { return }
            daemon.restarted = nil
        }
        .accessibilityElement(children: .contain)
    }
}

/// A session whose process is gone: say so, and offer to start it again (an agent picks up its conversation).
private struct EndedBar: View {
    let session: Session
    let daemon: Daemon
    /// The login shell's PATH, once known, for saying where Loom looked.
    @State private var path: [String] = []

    private var missing: Bool { session.detail == Daemon.notFound && session.agent != .shell }

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: Space.s8) {
                VStack(alignment: .leading, spacing: 0) {
                    if missing, let chosen = daemon.agentPaths[session.agent] {
                        Text("\(session.agent.name) isn’t at \((chosen as NSString).abbreviatingWithTildeInPath)").fontWeight(.semibold)
                        Text("It may have moved, or been uninstalled.").loomText(.footnote)
                    } else if missing {
                        Text("\(session.agent.name) isn’t on your PATH").fontWeight(.semibold)
                        Text(path.isEmpty ? "Looked where your login shell looks" : "Looked in " + looked).loomText(.footnote).lineLimit(1).truncationMode(.tail)
                    } else {
                        Text("\(session.agent.name) ended").fontWeight(.semibold)
                        if !session.detail.isEmpty, session.detail != "Ended" { Text(session.detail).loomText(.footnote) }
                    }
                }
                Spacer(minLength: 0)
                if missing {
                    Button("Choose \(session.agent.name)…") {
                        Task { if await Recovery.choose(session.agent) { resume() } }
                    }
                    .buttonStyle(QuietCapsuleButtonStyle())
                }
                Button(missing ? "Try Again" : session.agent == .shell ? "Start Again" : "Resume", action: resume)
                    .buttonStyle(ProminentButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .task(id: missing) { if missing { path = await Recovery.loginPath() } }
            .loomText(.body)
            .padding(EdgeInsets(top: Space.s8, leading: Space.s16, bottom: Space.s8, trailing: Space.s8))
            .frame(minHeight: Height.h44)
            .frame(maxWidth: 680)
            .glassSurface(radius: Radius.lgMax)
            .padding(Space.s16)
            .transition(.scale(scale: Scale.appear).combined(with: .opacity))
        }
    }

    private func resume() {
        Task { await daemon.request(.resumeSession(id: session.id, cols: 100, rows: 30)) }
    }

    /// The likeliest places first: where Homebrew and installers put agents.
    private var looked: String {
        let likely = path.filter { $0.hasPrefix("/opt/homebrew") || $0.hasPrefix("~/.local") || $0.hasPrefix("/usr/local") }
        let shown = (likely.isEmpty ? path : likely).prefix(3)
        return ListFormatter.localizedString(byJoining: Array(shown)) + (path.count > shown.count ? " and \(path.count - shown.count) more" : "")
    }
}

/// No folder yet.
private struct EmptyState: View {
    var body: some View {
        VStack(spacing: Space.s12) {
            Image(systemName: "folder").font(.system(size: 36, weight: .regular)).foregroundStyle(.secondary)
            Text("Open a folder to start").loomText(.title)
            Text("Chat with Claude Code or Codex in any folder, or open their terminal. They create and switch branches themselves.")
                .loomText(.body).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 380)
            Button("Open Folder…") { Workspace.shared.openFolder() }.buttonStyle(ProminentButtonStyle())
            let recent = RecentFolders.all.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(5)
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recent").loomText(.headline).padding(.horizontal, Space.s12)
                    VStack(spacing: 0) {
                        ForEach(Array(recent), id: \.path) { r in
                            Button {
                                Task {
                                    if case let .folderChanged(f) = await Daemon.shared.request(.addFolder(path: r.path)) { Workspace.shared.folder = f.id }
                                }
                            } label: {
                                HStack(spacing: Space.s8) {
                                    Image(systemName: "folder").foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(r.name)
                                        Text((r.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text(r.date.loomDay).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, Space.s12)
                                .frame(height: 42)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverFill(radius: Radius.md)
                            .accessibilityLabel("Open \(r.name), \(r.path)")
                        }
                    }
                    .padding(.vertical, Space.s4)
                    .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                }
                .loomText(.body)
                .frame(width: 380)
                .padding(.top, Space.s12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
