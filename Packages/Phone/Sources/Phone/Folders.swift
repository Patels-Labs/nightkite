// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Folders, the second tab: every folder open in Loom on the Mac, its branch, its agents and what's changed.
public struct FoldersView: View {
    let remote: Remote
    @Environment(\.go) private var go

    public init(remote: Remote) { self.remote = remote }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Header(title: "Folders", subtitle: "Open in Loom on \(remote.macName)")
                VStack(spacing: 12) {
                    ForEach(remote.folders) { f in
                        Button { go(.folder(f.id)) } label: { card(f) }.buttonStyle(Pressable())
                    }
                }
                Text(remote.folders.isEmpty ? "Open a folder in Loom on your Mac and it shows here." : "Add and remove folders in Loom on your Mac.")
                    .font(P.foot).foregroundStyle(P.secondary).padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(P.ground)
        .watchingFiles(remote, remote.folders.map(\.id))
    }

    private func card(_ f: Folder) -> some View {
        let files = remote.files[f.id]
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name).font(P.headline).foregroundStyle(.primary)
                    Text(tilde(f.path)).font(P.monoSmall).foregroundStyle(P.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(P.secondary)
            }
            HStack(spacing: 8) {
                if let branch = files?.branch { BranchChip(name: branch) }
                Text(summary(f.id)).font(P.sub).foregroundStyle(P.secondary).lineLimit(1)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }

    /// "1 needs you · 1 working · 5 changed".
    private func summary(_ folder: UInt32) -> String {
        let s = remote.sessions.filter { $0.folder == folder && !$0.archived }
        var words: [String] = []
        for (state, name) in [(SessionState.needsYou, "needs you"), (.working, "working"), (.idle, "ready to review")] {
            let n = s.filter { $0.state == state || (state == .working && $0.state == .starting) }.count
            if n > 0 { words.append("\(n) \(name)") }
        }
        if words.isEmpty { words.append("No agents") }
        if let changed = remote.files[folder]?.changed.count { words.append(changed == 0 ? "clean" : "\(changed) changed") }
        return words.joined(separator: " · ")
    }
}

/// One folder: its agents, or the files they changed since the last commit. + starts an agent here.
public struct FolderView: View {
    let remote: Remote
    let id: UInt32
    let newAgent: (UInt32) -> Void
    @State private var showing = Showing.agents
    @Environment(\.go) private var go

    enum Showing: Hashable { case agents, changes }

    /// `changes`: open on its changes (renders).
    public init(remote: Remote, id: UInt32, changes: Bool = false, newAgent: @escaping (UInt32) -> Void) {
        self.remote = remote
        self.id = id
        self.newAgent = newAgent
        _showing = State(initialValue: changes ? .changes : .agents)
    }

    private var sessions: [Session] { remote.sessions.filter { $0.folder == id && !$0.archived }.sorted { $0.active > $1.active } }
    private var changed: [FileEntry] { remote.files[id]?.changed ?? [] }

    public var body: some View {
        if let folder = remote.folder(id) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(folder.name).font(P.title).accessibilityAddTraits(.isHeader)
                        HStack(spacing: 8) {
                            if let branch = remote.files[id]?.branch { BranchChip(name: branch) }
                            Text(tilde(folder.path)).font(P.monoSmall).foregroundStyle(P.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Picker("Show", selection: $showing.animation(P.quick)) {
                        Text("Agents · \(sessions.count)").tag(Showing.agents)
                        Text("Changes · \(changed.count)").tag(Showing.changes)
                    }
                    .pickerStyle(.segmented)
                    switch showing {
                    case .agents: agents
                    case .changes: changes
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(P.ground)
            .watchingFiles(remote, [id])
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { newAgent(id) } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New agent in \(folder.name)")
                }
            }
        } else {
            Gone(text: "This folder is no longer open in Loom on your Mac.")
        }
    }

    @ViewBuilder private var agents: some View {
        if sessions.isEmpty {
            Text("No agents in this folder. Start one with +.").font(P.sub).foregroundStyle(P.secondary).padding(.horizontal, 16)
        } else {
            RowGroup {
                ForEach(sessions) { s in
                    SessionRow(remote: remote, session: s) { go(.session(s.id)) }
                }
            }
        }
    }

    @ViewBuilder private var changes: some View {
        if remote.files[id] == nil {
            ProgressView().frame(maxWidth: .infinity).padding(24)
        } else if changed.isEmpty {
            Text("Nothing changed since the last commit.").font(P.sub).foregroundStyle(P.secondary).padding(.horizontal, 16)
        } else {
            RowGroup(foot: "Since the last commit\(remote.files[id]?.truncated == true ? ", in the files the Mac listed" : ""). Commit and push from your Mac, or ask an agent to.") {
                ForEach(changed, id: \.path) { f in
                    Button { go(.diff(folder: id, path: f.path)) } label: { FileRow(remote: remote, entry: f, detail: true) }
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

/// A changed file: git's letter, its name, and where it is and who changed it.
struct FileRow: View {
    let remote: Remote
    let entry: FileEntry
    /// Show its folder and who changed it under the name; else the whole path on one line.
    var detail = false

    var body: some View {
        HStack(spacing: 12) {
            Text(entry.status ?? "?")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(entry.status == "A" || entry.status == "U" ? P.added : entry.status == "D" ? P.removed : Color.primary)
                .frame(width: 24, height: 24)
                .background(P.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel(Self.words(entry.status))
            VStack(alignment: .leading, spacing: 0) {
                Text(detail ? name : entry.path).font(P.mono).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                if detail { Text(under).font(P.foot).foregroundStyle(P.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(P.secondary)
        }
        .padding(.horizontal, 16)
        .frame(height: detail ? P.row : 52)
        .contentShape(Rectangle())
    }

    private var name: String { entry.path.split(separator: "/").last.map(String.init) ?? entry.path }
    private var under: String {
        let dir = entry.path.split(separator: "/").dropLast().joined(separator: "/")
        let who = entry.by.last.flatMap { remote.session($0)?.title } ?? (entry.by.isEmpty ? "changed outside an agent" : "an agent")
        return dir.isEmpty ? who : "\(dir) · \(who)"
    }

    static func words(_ status: String?) -> String {
        switch status {
        case "A": "Added"
        case "D": "Deleted"
        case "U": "New"
        case "C": "Conflict"
        default: "Modified"
        }
    }
}

/// A changed file's diff, edge to edge, and the agent that wrote it.
public struct DiffView: View {
    let remote: Remote
    let folder: UInt32
    let path: String
    @State private var lines: [String]?
    @State private var truncated = false
    /// Given its lines up front (renders): don't ask the Mac.
    private let preset: Bool
    /// The screen's width: short diffs still fill it.
    @State private var width: CGFloat = 0
    @State private var failure: String?
    @Environment(\.go) private var go

    /// `lines`: a diff to show without asking the Mac (renders).
    public init(remote: Remote, folder: UInt32, path: String, lines: [String]? = nil) {
        self.remote = remote
        self.folder = folder
        self.path = path
        _lines = State(initialValue: lines)
        preset = lines != nil
    }

    private var entry: FileEntry? { remote.files[folder]?.changed.first { $0.path == path } }

    public var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if let s = entry?.by.last.flatMap({ remote.session($0) }) {
                    Button { go(.session(s.id)) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left").font(.system(size: 15)).foregroundStyle(P.secondary)
                            Text("\(s.title) · \(remote.name(of: s))").font(P.sub).foregroundStyle(.primary).lineLimit(1)
                            Spacer(minLength: 0)
                            Text("wrote it").font(P.sub).foregroundStyle(P.secondary)
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(P.secondary)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: P.target)
                        .background(P.card, in: Capsule())
                    }
                    .buttonStyle(Pressable())
                    .padding(16)
                }
                if let failure {
                    Text(failure).font(P.sub).foregroundStyle(P.secondary).padding(16)
                } else if let lines {
                    // Long lines scroll sideways, all together; every row as wide as the longest, and the screen.
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(Self.numbered(lines).enumerated()), id: \.offset) { _, l in DiffLine(line: l) }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: width, alignment: .leading)
                    }
                    if truncated { Text("The rest is too long to show here.").font(P.foot).foregroundStyle(P.secondary).padding(16) }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(24)
                }
            }
            .padding(.bottom, 24)
        }
        .background(P.terminal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .watchingFiles(remote, [folder])
        // Again whenever the file changes again (an agent still at it, or a revert).
        .task(id: entry) {
            guard !preset else { return }
            switch await remote.diff(path, in: folder) {
            case let .success(d): (lines, truncated, failure) = (d.lines, d.truncated, nil)
            case let .failure(r): failure = r.message
            }
        }
        #if os(iOS)
        .navigationTitle(path.split(separator: "/").last.map(String.init) ?? path)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        #endif
    }

    struct Numbered: Sendable { let number: Int?; let mark: Character; let text: String }

    /// Each line with its number in the new file (none for removed lines and hunk headers).
    nonisolated static func numbered(_ lines: [String]) -> [Numbered] {
        var n = 0
        return lines.map { l in
            if l.hasPrefix("@@") {
                // "@@ -a,b +c,d @@": the new file's lines start at c.
                if let plus = l.split(separator: " ").first(where: { $0.hasPrefix("+") }) {
                    n = (Int(plus.dropFirst().split(separator: ",").first ?? "") ?? 1) - 1
                }
                return Numbered(number: nil, mark: "@", text: l)
            }
            // "\ No newline at end of file": about the line before, not a line of its own.
            if l.hasPrefix("\\") { return Numbered(number: nil, mark: "@", text: l) }
            let mark = l.first ?? " "
            if mark == "-" { return Numbered(number: nil, mark: "-", text: String(l.dropFirst())) }
            n += 1
            return Numbered(number: n, mark: mark == "+" ? "+" : " ", text: mark == "+" || mark == " " ? String(l.dropFirst()) : l)
        }
    }
}

private struct DiffLine: View {
    let line: DiffView.Numbered

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(line.number.map(String.init) ?? "").frame(width: 40, alignment: .trailing).padding(.trailing, 12).foregroundStyle(P.secondary)
            Text(line.mark == "@" || line.mark == " " ? " " : String(line.mark)).frame(width: 12, alignment: .leading)
            Text(line.text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
        }
        .font(P.monoTiny)
        .foregroundStyle(color)
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)  // as wide as the longest line, so the fills line up
        .background(fill)
    }

    private var color: Color {
        switch line.mark {
        case "+": P.added
        case "-": P.removed
        case "@": P.secondary
        default: Color.primary
        }
    }

    private var fill: Color {
        switch line.mark {
        case "+": P.addedFill
        case "-": P.removedFill
        default: .clear
        }
    }
}

/// The git branch, as a chip.
struct BranchChip: View {
    let name: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 11, weight: .semibold))
            Text(name).lineLimit(1)
        }
        .font(P.monoSmall)
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(P.fill, in: Capsule())
        .accessibilityLabel("Branch \(name)")
    }
}

/// Said where a thing used to be.
struct Gone: View {
    let text: String
    var body: some View {
        Text(text).font(P.sub).foregroundStyle(P.secondary).multilineTextAlignment(.center).padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(P.ground)
    }
}

/// A card that presses in like a button.
struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.12, bounce: 0), value: configuration.isPressed)
    }
}

/// "~/Code/atlas-api": a Mac path, as people read it.
func tilde(_ path: String) -> String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count > 3, parts[1] == "Users" else { return path }
    return "~/" + parts.dropFirst(3).joined(separator: "/")
}

extension View {
    /// Keeps these folders' files current while the view is on screen.
    func watchingFiles(_ remote: Remote, _ folders: [UInt32]) -> some View {
        modifier(WatchFiles(remote: remote, folders: folders))
    }
}

private struct WatchFiles: ViewModifier {
    let remote: Remote
    let folders: [UInt32]
    @State private var watching: Set<UInt32> = []

    func body(content: Content) -> some View {
        content
            .onAppear { sync(folders) }
            .onChange(of: folders) { _, now in sync(now) }
            .onDisappear {
                for f in watching { remote.unwatchFiles(f) }
                watching = []
            }
    }

    private func sync(_ now: [UInt32]) {
        let want = Set(now)
        for f in want.subtracting(watching) { remote.watchFiles(f) }
        for f in watching.subtracting(want) { remote.unwatchFiles(f) }
        watching = want
    }
}
