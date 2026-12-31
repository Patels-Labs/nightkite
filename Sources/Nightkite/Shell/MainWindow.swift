// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// The main window: sessions on the left (glass), the session in front on a solid surface, tabs floating above it.
struct MainWindow: View {
    @State private var daemon = Daemon.shared
    @State private var workspace = Workspace.shared
    @State private var welcome = Welcome.shared

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(daemon: daemon, workspace: workspace)
                .frame(width: 240)
            panel
            if showsHistory, let folder = overviewFolder {
                CommitPanel(daemon: daemon, workspace: workspace, folder: folder).frame(width: 240)
            } else if let key = frontPull {
                PullPanel(daemon: daemon, workspace: workspace, key: key).frame(width: 240)
            } else if let folder = filesFolder {
                FilesPanel(daemon: daemon, folder: folder).frame(width: 240)
            }
        }
        // Under the welcome, nothing takes a click, a shortcut or VoiceOver's focus. As it leaves, the app rises
        // into place (`scale.appear`) while the welcome's sky lifts away over it (`Welcome.leave`).
        .disabled(welcome.shown)
        .accessibilityHidden(welcome.shown)
        .scaleEffect(welcome.shown && !Motion.reduced ? Scale.appear : 1)
        .opacity(welcome.shown ? 0 : 1)
        .overlay {
            if welcome.shown {
                WelcomeView(daemon: daemon)
                    .transition(Motion.reduced ? .opacity : .scale(scale: 1.04).combined(with: .opacity))
            }
        }
        .background(WindowGlass())
        .background(TrafficLightInset())
        .background(IntroAnchor())
        .ignoresSafeArea()
        .animation(Motion.snap.animation, value: workspace.paletteShown)
        .frame(minWidth: 1120, minHeight: 520)
        .task {
            if Snapshot.settings != nil { SettingsView.show() }
            if Snapshot.history { workspace.showOverview(.history) }
            if Snapshot.pulls { workspace.showOverview(.pulls) }
            if Snapshot.palette != nil { workspace.paletteShown = true }
            await daemon.start()
        }
        .onChange(of: front?.folder) { if let f = front?.folder { workspace.folder = f } }
        .onChange(of: daemon.folders) {
            guard daemon.loaded else { return }
            if !daemon.folders.contains(where: { $0.id == workspace.folder }) { workspace.folder = daemon.folders.first?.id }
            workspace.prune(to: daemon.sessions)  // a removed folder's file tabs go with it
        }
        .onChange(of: daemon.sessions) {
            Notifier.shared.badge(daemon.sessions)
            if daemon.loaded { workspace.prune(to: daemon.sessions) }
        }
        // The first state can match what's already there (no sessions): prune restored tabs then too.
        .onChange(of: daemon.loaded) { if daemon.loaded { workspace.prune(to: daemon.sessions) } }
    }

    /// The content is a solid panel set into the glass: the sidebars' glass runs above and below it, so the
    /// two sidebars read as one frame around it. Corners: radius.lg, about the window's radius less the 8 pt inset.
    private var panel: some View {
        ZStack(alignment: .top) {
            Surface.content
            stage
            if !daemon.folders.isEmpty { Toolbar(daemon: daemon, workspace: workspace) }
            if workspace.paletteShown {
                CommandPalette(daemon: daemon, workspace: workspace)
                    .transition(.scale(scale: Scale.appear, anchor: .top).combined(with: .opacity))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Radius.lg, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5) }
        .padding(.vertical, Space.s8)
        .padding(.trailing, filesFolder == nil ? Space.s8 : 0)
    }

    @ViewBuilder private var stage: some View {
        if workspace.selected == Workspace.overview, let folder = overviewFolder {
            if showsHistory {
                HistoryView(daemon: daemon, workspace: workspace, folder: folder).id(folder.id)
            } else if workspace.shows == .pulls {
                PullsView(daemon: daemon, workspace: workspace, folder: folder).id(folder.id)
            } else {
                Overview(daemon: daemon, workspace: workspace, folder: folder)
            }
        } else if workspace.selected == Workspace.search {
            SearchView(daemon: daemon, workspace: workspace)
        } else if workspace.selected == Workspace.archive {
            ArchiveView(daemon: daemon, workspace: workspace)
        } else if workspace.selected == Workspace.review, let folder = overviewFolder {
            ReviewView(daemon: daemon, workspace: workspace, folder: folder).id(folder.id)
        } else if let (f, path) = workspace.selected.flatMap(Workspace.parseFile), let folder = daemon.folders.first(where: { $0.id == f }) {
            FileView(daemon: daemon, workspace: workspace, folder: folder, path: path).id(workspace.selected)
        } else if let key = frontPull {
            PullView(daemon: daemon, workspace: workspace, key: key).id(key)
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
                Text("No session open").nightText(.title)
                Text("Pick one on the left, or start a new agent.").nightText(.body).foregroundStyle(.secondary)
                Button("New Agent") { workspace.newAgentShown = true }.prominentButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !daemon.loaded {
            // Starting nightd, or retrying it: say so rather than show an empty window.
            VStack(spacing: Space.s12) {
                ProgressView().controlSize(.small)
                Text("Connecting to Nightkite’s core…").nightText(.body).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        }
    }

    /// The Files panel answers the session in front; with none, the overview's folder.
    private var filesFolder: Folder? {
        daemon.folders.first { $0.id == front?.folder } ?? overviewFolder
    }

    /// The pull request in front, while its folder is here.
    private var frontPull: Daemon.PullKey? {
        workspace.selected.flatMap(Workspace.parsePull).flatMap { key in daemon.folders.contains { $0.id == key.folder } ? key : nil }
    }

    private var showsHistory: Bool { workspace.shows == .history && workspace.selected == Workspace.overview }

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
        case _ where id.hasPrefix("p:"):
            guard let key = Workspace.parsePull(id), daemon.folders.contains(where: { $0.id == key.folder }) else { return nil }
            return CapsuleTab(id: id, symbol: Pull.symbol, title: ["#\(key.number)", daemon.pull(key)?.title].compactMap { $0 }.joined(separator: " "))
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
                                          accessibilityLabel: "\(["Agents": "All agents in", "History": "History of"][workspace.shows.rawValue] ?? "Pull requests of") \(folder?.name ?? "the folder")")
                CapsuleTabs([overview] + workspace.tabs.compactMap { tab($0) },
                            selection: Binding(get: { workspace.selected }, set: { workspace.selected = $0 }),
                            onClose: { workspace.close($0) })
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
    /// Why switching a session between chat and terminal didn't happen (it's busy, say), in place of its summary.
    @State private var refused: String?
    var body: some View {
        HStack(spacing: Space.s4) {
            if workspace.selected == Workspace.overview, let f = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first {
                let n = daemon.sessions.count { $0.folder == f.id && !$0.archived }
                let log = daemon.log.flatMap { workspace.shows == .history && $0.folder == f.id ? $0 : nil }
                if workspace.shows == .history, workspace.commitFile != nil, let c = workspace.commit.flatMap({ log?.graph.row(of: $0) }).map({ log!.graph.commits[$0] }) {
                    Text(f.name).foregroundStyle(.secondary).padding(.horizontal, 6).help(f.path)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    Button { workspace.commitFile = nil } label: {
                        Text("History").foregroundStyle(.secondary).padding(.horizontal, 6).frame(height: Height.h24)
                    }
                    .buttonStyle(HoverButtonStyle(radius: Radius.xs))
                    .help("Back to the graph")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(c.subject).fontWeight(.semibold).padding(.horizontal, 6)
                } else {
                    Text(f.name).fontWeight(.semibold).padding(.horizontal, 6).help(f.path)
                    Text(note(f, agents: n))
                        .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                }
                Spacer(minLength: Space.s8)
                let changed = daemon.files[f.id]?.tree.entries.count { !$0.dir && $0.status != nil } ?? 0
                if changed > 0, workspace.shows == .agents {
                    Button(changed == 1 ? "Review 1 Change" : "Review \(changed) Changes") { workspace.open(Workspace.review) }
                        .quietButton(small: true)
                }
                ChoiceTrack("Show the folder’s", options: Workspace.Shows.allCases.map { .init(id: $0.rawValue, name: $0.rawValue) },
                            chosen: workspace.shows.rawValue) { workspace.shows = .init(rawValue: $0) ?? .agents }
                    .fixedSize()
            } else if workspace.selected == Workspace.review, let f = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first {
                let changed = daemon.files[f.id]?.tree.entries.count { !$0.dir && $0.status != nil } ?? 0
                Text(f.name).foregroundStyle(.secondary).padding(.horizontal, 6).help(f.path)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Changes").fontWeight(.semibold).padding(.horizontal, 6)
                Text([daemon.files[f.id]?.branch, changed == 1 ? "1 changed file" : "\(changed) changed files"].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
            } else if workspace.selected == Workspace.search {
                Text("All sessions").foregroundStyle(.secondary).padding(.horizontal, 6)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                let key = workspace.searchKey
                Text("“\(key.query)”").fontWeight(.semibold).truncationMode(.middle).padding(.horizontal, 6)
                if let found = daemon.found, found.key == key, !key.query.isEmpty {
                    let n = found.hits.count { h in daemon.sessions.contains { $0.id == h.session } }
                    Text(n == 1 ? "1 result" : "\(n) results").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                }
            } else if let id = workspace.selected, let key = Workspace.parsePull(id), let folder = daemon.folders.first(where: { $0.id == key.folder }) {
                Button { workspace.showOverview(.pulls) } label: {
                    Text(folder.name).foregroundStyle(.secondary).padding(.horizontal, 6).frame(height: Height.h24)
                }
                .buttonStyle(HoverButtonStyle(radius: Radius.xs))
                .help("Back to its pull requests")
                .accessibilityLabel("\(folder.name), back to its pull requests")
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                HStack(spacing: 6) {
                    Image(systemName: Pull.symbol).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("#\(String(key.number))").fontWeight(.semibold)
                }
                .padding(.horizontal, 6)
                Spacer(minLength: Space.s8)
                ChoiceTrack("Show the pull request’s", options: Workspace.PullView.Part.allCases.map { .init(id: $0.rawValue, name: $0.rawValue) },
                            chosen: (workspace.pullViews[id]?.part ?? .conversation).rawValue) { workspace.pullViews[id, default: .init()].part = .init(rawValue: $0) ?? .conversation }
                    .fixedSize()
            } else if let id = workspace.selected, let (f, path) = Workspace.parseFile(id), let folder = daemon.folders.first(where: { $0.id == f }) {
                Text(folder.name).foregroundStyle(.secondary).padding(.horizontal, 6).help(folder.path)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(path).fontWeight(.semibold).truncationMode(.head).padding(.horizontal, 6)
                if let by = daemon.files[f]?.tree.entries.first(where: { $0.path == path })?.by.last, let s = daemon.sessions.first(where: { $0.id == by }) {
                    Text("changed by \(s.title)").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
                }
                Spacer(minLength: Space.s8)
                if FileView.kind(path) == .markdown {
                    ChoiceTrack("Markdown view", options: Workspace.MarkdownMode.allCases.map { .init(id: $0.rawValue, name: $0.rawValue) },
                                chosen: (workspace.markdownModes[id] ?? .split).rawValue) { m in
                        workspace.markdownModes[id] = Workspace.MarkdownMode(rawValue: m)
                    }
                    .fixedSize()
                }
            } else if workspace.selected == Workspace.archive {
                let n = daemon.sessions.count(where: \.archived)
                Text("Archived").fontWeight(.semibold).padding(.horizontal, 6)
                Text(n == 1 ? "1 session" : "\(n) sessions").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, Space.s4)
            } else if let s = daemon.sessions.first(where: { $0.id == workspace.selected }) {
                let folder = daemon.folders.first { $0.id == s.folder }
                // One element for VoiceOver ("demo, Shell"): hiding the two icons alone didn't keep them out of its tree.
                HStack(spacing: 0) {
                    Text(folder?.name ?? "").foregroundStyle(.secondary).padding(.horizontal, 6).help(folder?.path ?? "")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Image(systemName: s.agent.symbol).foregroundStyle(.secondary)
                        Text(s.title).fontWeight(.semibold)
                    }
                    .padding(.horizontal, 6)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([folder?.name, s.title].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAddTraits(.isHeader)
                Text(refused ?? s.summary).font(.system(size: 12)).foregroundStyle(refused == nil ? Color.secondary : Color.red)
                    .padding(.leading, Space.s4)
                    .id(refused ?? s.summary)
                    .transition(.opacity)
                Spacer(minLength: Space.s8)
                // Claude shows either way (its terminal for fast mode, or to sign in), so it can always come back.
                if s.agent == .claude, s.state != .ended {
                    ChoiceTrack("Show as", options: [.init(id: "chat", name: "Chat"), .init(id: "terminal", name: "Terminal")],
                                chosen: s.chat ? "chat" : "terminal") { v in
                        Task { refused = await daemon.failure(.setView(session: s.id, chat: v == "chat")) }
                    }
                    .fixedSize()
                }
            }
            if daemon.restarted != nil {
                // The overview and a session's crumbs end in a spacer already.
                if workspace.selected != Workspace.overview, !daemon.sessions.contains(where: { $0.id == workspace.selected }) { Spacer(minLength: Space.s8) }
                RestartNote(daemon: daemon)
            }
        }
        .nightText(.body)
        .lineLimit(1)
        .frame(height: Height.h28)
        .animation(Motion.quick.animation, value: workspace.selected)
        .onChange(of: workspace.selected) { refused = nil }
        .onChange(of: daemon.sessions.first { $0.id == workspace.selected }?.state) { refused = nil }  // not busy any more, say
    }

    /// Beside the folder's name: what the overview shows of it.
    private func note(_ f: Folder, agents n: Int) -> String {
        switch workspace.shows {
        case .agents: [daemon.files[f.id]?.branch, n == 1 ? "1 agent" : "\(n) agents"].compactMap { $0 }.joined(separator: " · ")
        case .history: daemon.log?.folder == f.id && daemon.log?.problem != nil ? "" : "All branches"
        case .pulls: daemon.pulls[f.id]?.value.map { "\($0.open.formatted()) open" } ?? ""
        }
    }
}

/// Nightkite's core (nightd) restarted while the app ran: say so, and what it did to the agents, for a minute.
private struct RestartNote: View {
    let daemon: Daemon

    var body: some View {
        // Sessions don't survive a restart yet (no per-agent holders): it ends them, and they're resumable.
        let stopped = daemon.sessions.count { $0.detail.hasSuffix("core restarted") && !$0.archived }
        HStack(spacing: Space.s8) {
            Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
            Text("Nightkite’s core restarted.")
            Text(stopped == 0 ? "No agents were running." : stopped == 1 ? "1 agent stopped; resume it from its tab." : "\(stopped) agents stopped; resume them from their tabs.")
                .foregroundStyle(.secondary)
            Button("Details") {
                SettingsView.show("About/Made for Nightkite")
                daemon.restarted = nil
            }
            .quietButton(small: true)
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
    /// The login shell's PATH, once known, for saying where Nightkite looked.
    @State private var path: [String] = []

    private var missing: Bool { session.detail == Daemon.notFound && session.agent != .shell }

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: Space.s8) {
                VStack(alignment: .leading, spacing: 0) {
                    if missing, let chosen = daemon.agentPaths[session.agent] {
                        Text("\(session.agent.name) isn’t at \((chosen as NSString).abbreviatingWithTildeInPath)").fontWeight(.semibold)
                        Text("It may have moved, or been uninstalled.").nightText(.footnote)
                    } else if missing {
                        Text("\(session.agent.name) isn’t on your PATH").fontWeight(.semibold)
                        Text(path.isEmpty ? "Looked where your login shell looks" : "Looked in " + looked).nightText(.footnote).lineLimit(1).truncationMode(.tail)
                    } else {
                        Text("\(session.agent.name) ended").fontWeight(.semibold)
                        if !session.detail.isEmpty, session.detail != "Ended" { Text(session.detail).nightText(.footnote) }
                    }
                }
                Spacer(minLength: 0)
                if missing {
                    Button("Choose \(session.agent.name)…") {
                        Task { if await Recovery.choose(session.agent) { resume() } }
                    }
                    .quietButton()
                }
                Button(missing ? "Try Again" : session.agent == .shell ? "Start Again" : "Resume", action: resume)
                    .prominentButton()
                    .keyboardShortcut(.defaultAction)
            }
            .task(id: missing) { if missing { path = await Recovery.loginPath() } }
            .nightText(.body)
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
            Text("Open a folder to start").nightText(.title)
            Text("Chat with Claude Code or Codex in any folder, or open their terminal. They create and switch branches themselves.")
                .nightText(.body).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 380)
            Button("Open Folder…") { Workspace.shared.openFolder() }.prominentButton()
            let recent = RecentFolders.all.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(5)
            if !recent.isEmpty {
                TileGroup("Recent") {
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
                                Text(r.date.nightDay).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, Space.s12)
                            .frame(height: 42)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverButtonStyle(radius: Radius.md))
                        .accessibilityLabel("Open \(r.name), \(r.path)")
                    }
                }
                .nightText(.body)
                .frame(width: 380)
                .padding(.top, Space.s12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
