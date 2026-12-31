// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// The folder's commits on every branch, as a graph. Choosing a merge lights up what it brought in; the right column
/// (`CommitPanel`) says what the chosen one changed, and a file picked there shows here in place of the graph.
struct HistoryView: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    @FocusState private var focused: Bool

    var body: some View {
        let log = daemon.log.flatMap { $0.folder == folder.id ? $0 : nil }
        ZStack {  // not a Group: that would put the focus on whichever of these shows, and lose it as they change
            if let file = workspace.commitFile, let hash = workspace.commit {
                FileDiffPane(daemon: daemon, key: .init(folder: folder.id, path: file.path, commit: hash, old: file.old), file: file)
            } else if let log, let problem = log.problem {
                Text(problem).nightText(.body).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let log {
                list(log)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Reading the history")
            }
        }
        .padding(EdgeInsets(top: 88, leading: Space.s8, bottom: Space.s8, trailing: Space.s8))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(keys: [.return]) { press in
            if press.modifiers.contains(.command) {
                guard let log = daemon.log, log.folder == folder.id, let url = log.github.flatMap({ page in workspace.commit.flatMap(log.graph.row).flatMap { log.graph.commits[$0].page(on: page) } }) else { return .ignored }
                NSWorkspace.shared.open(url)
                return .handled
            }
            guard workspace.commitFile == nil, let first = files.first else { return .ignored }
            workspace.commitFile = first
            return .handled
        }
        .onKeyPress(.escape) {
            guard workspace.commitFile != nil else { return .ignored }
            workspace.commitFile = nil
            return .handled
        }
        .onAppear {
            daemon.watch(folder.id)  // a commit made while you look shows as it lands
            daemon.showLog(folder.id)
            focused = true
        }
        .onDisappear {
            daemon.unwatch(folder.id)
            daemon.hideLog(folder.id)
        }
        // What's checked out until you choose; again when the chosen commit is rebased away.
        .onChange(of: log?.tips, initial: true) {
            guard let g = log?.graph, workspace.commit.flatMap(g.row) == nil else { return }
            workspace.commit = g.commits.isEmpty ? nil : g.commits[g.head ?? 0].hash
        }
    }

    private var files: [ChangedFile] {
        daemon.commit.flatMap { $0.folder == folder.id && $0.hash == workspace.commit ? $0.files : nil } ?? []
    }

    /// The next commit; the next file, while one shows.
    private func move(_ by: Int) -> KeyPress.Result {
        if let file = workspace.commitFile {
            guard let i = files.firstIndex(of: file), files.indices.contains(i + by) else { return .handled }
            workspace.commitFile = files[i + by]
        } else {
            guard let g = daemon.log?.graph, let i = workspace.commit.flatMap(g.row), g.commits.indices.contains(i + by) else { return .handled }
            workspace.commit = g.commits[i + by].hash
        }
        return .handled
    }

    private func list(_ log: Daemon.FolderLog) -> some View {
        CommitList(graph: log.graph, tips: log.tips, more: log.more, github: log.github, chosen: workspace.commit.flatMap(log.graph.row), accent: Accent.shared.id) {
            workspace.commit = log.graph.commits[$0].hash
            focused = true
        }
    }
}

extension Commit {
    /// Without a remote's copy of a branch that's here, at the same commit.
    var shownRefs: [GitRef] {
        let here = Set(refs.filter { $0.kind == .branch }.map(\.name))
        return refs.filter { r in r.kind != .remote || !here.contains(r.name.split(separator: "/", maxSplits: 1).last.map(String.init) ?? "") }
    }
}

/// The right column in History, in place of the files: what the chosen commit says and changed.
struct CommitPanel: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder

    var body: some View {
        let graph = daemon.log.flatMap { $0.folder == folder.id ? $0.graph : nil }
        VStack(alignment: .leading, spacing: 0) {
            if let graph, let row = workspace.commit.flatMap(graph.row) {
                let c = graph.commits[row], when = Date(timeIntervalSince1970: TimeInterval(c.at))
                let detail = daemon.commit.flatMap { $0.folder == folder.id && $0.hash == c.hash ? $0 : nil }
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text(c.subject).fontWeight(.semibold).lineSpacing(2).lineLimit(4).accessibilityAddTraits(.isHeader)
                    Text("\(c.author) · \(when.nightAgo) · \(Text(c.short).font(.system(size: 11, design: .monospaced)))")
                        .nightText(.footnote).lineLimit(1).help("\(when.formatted(date: .long, time: .shortened))\n\(c.hash)")
                }
                .nightText(.body)
                .textSelection(.enabled)
                .padding(.horizontal, Space.s12)
                .padding(.top, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if c.parents.count > 1 {
                            Text(brought(graph.brought(by: row))).nightText(.body).lineSpacing(3).padding(.horizontal, Space.s12).padding(.top, Space.s12)
                        }
                        if let detail, !detail.body.isEmpty {
                            Text(detail.body).nightText(.footnote).lineSpacing(3).textSelection(.enabled).padding(.horizontal, Space.s12).padding(.top, Space.s12)
                        }
                        if let problem = detail?.problem {
                            Text("Couldn’t read this commit: \(problem)").nightText(.footnote).padding(.horizontal, Space.s12).padding(.top, Space.s12)
                        } else if let detail {
                            Text(detail.files.count == 1 ? "1 file changed" : "\(detail.files.count.formatted()) files changed" + (detail.truncated ? ", and more" : ""))
                                .nightText(.footnote).padding(.horizontal, Space.s12).frame(height: Height.h28).padding(.top, Space.s8)
                            LazyVStack(spacing: 0) { ForEach(detail.files, id: \.self) { f in ChangedFileRow(file: f, shown: workspace.commitFile == f) { workspace.commitFile = f } } }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s8)
        .padding(.bottom, Space.s8)
        .task(id: "\(folder.id) \(workspace.commit ?? "")") {
            // Held down, an arrow passes a commit every few milliseconds: ask for the one it stops on.
            guard let hash = workspace.commit, (try? await Task.sleep(for: .milliseconds(60))) != nil else { return }
            daemon.showCommit(folder.id, hash)
        }
    }

    private func brought(_ b: (rows: Set<Int>, whole: Bool)) -> String {
        if b.rows.isEmpty { return b.whole ? "Brought in nothing new." : "What it brought in is older than this list." }
        return "Brought in \(b.whole ? "" : "at least ")\(b.rows.count == 1 ? "1 commit" : "\(b.rows.count.formatted()) commits"), lit in the graph."
    }
}

/// A changed file in the right column: its name and how much of it changed.
struct ChangedFileRow: View {
    let file: ChangedFile
    let shown: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: Space.s8) {
                Text((file.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                LineCounts(file: file)
            }
            .nightText(.body)
            .padding(.horizontal, Space.s12)
            .frame(height: Height.h28)
        }
        .buttonStyle(RowButtonStyle(selected: shown))
        .help(file.old.map { "\(file.path)\nMoved from \($0)" } ?? file.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([file.path, file.old.map { "moved from \($0)" }, file.added.map { "\($0) added, \(file.removed ?? 0) removed" } ?? "not text"].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(shown ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, open)
    }
}

private struct LineCounts: View {
    let file: ChangedFile

    var body: some View {
        if file.old != nil, file.added == 0, file.removed == 0 {
            Text("moved").nightText(.footnote)
        } else if let added = file.added, let removed = file.removed {
            HStack(spacing: Space.s4) {
                Text("+\(added)").foregroundStyle(Diff.added)
                Text("−\(removed)").foregroundStyle(Diff.removed)
            }
            .font(.system(size: 11, design: .monospaced))
            .fixedSize()
        }
    }
}

/// What a commit or a pull request changed in one file: Review's diff, without the notes, and with `under` below each
/// line (what people said about it).
struct FileDiffPane<Under: View>: View {
    let daemon: Daemon
    let key: Daemon.DiffKey
    let file: ChangedFile
    @ViewBuilder let under: (DiffLine) -> Under

    var body: some View {
        let shown = daemon.shownDiff.flatMap { $0.key == key ? $0 : nil }
        let lines = DiffLine.parse(shown?.lines ?? [])
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s8) {
                Text(file.path).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                if let old = file.old { Text("from \(old)").nightText(.footnote).lineLimit(1).truncationMode(.middle) }
                Spacer(minLength: 0)
                LineCounts(file: file)
            }
            .padding(.horizontal, Space.s12)
            .frame(height: 42)
            if shown == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Reading the diff")
            } else if file.added == nil, lines.allSatisfy({ $0.sign == "@" && $0.text.hasPrefix("Binary") }) {
                Text("Not a text file, so there are no lines to show.").nightText(.footnote).padding(Space.s12).frame(maxHeight: .infinity, alignment: .top)
            } else if lines.isEmpty, shown?.truncated != true {
                Text(file.old == nil ? "No lines changed." : "Moved, with no lines changed.").nightText(.footnote).padding(Space.s12).frame(maxHeight: .infinity, alignment: .top)
            } else {
                DiffLines(lines: lines, truncated: shown?.truncated == true) { line in
                    DiffRow(line: line)
                    under(line)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tileSurface()
        .task(id: key) { daemon.showDiff(key) }
        .onDisappear { daemon.hideDiff(key) }
    }
}

extension FileDiffPane where Under == EmptyView {
    init(daemon: Daemon, key: Daemon.DiffKey, file: ChangedFile) { self.init(daemon: daemon, key: key, file: file) { _ in EmptyView() } }
}

extension Date {
    /// How long ago, as a column of a list says it: "now", "12 min", "3 h", "2 days", "3 weeks", then "Nov 30", "Nov 2024".
    var nightAgo: String {
        let s = Int(Date.now.timeIntervalSince(self))
        func of(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(s / 60) min"
        case ..<86400: return "\(s / 3600) h"
        case ..<604_800: return of(s / 86400, "day")
        case ..<2_419_200: return of(s / 604_800, "week")
        default:
            let day = formatted(.dateTime.month(.abbreviated).day())
            return Calendar.current.isDate(self, equalTo: .now, toGranularity: .year) ? day : formatted(.dateTime.month(.abbreviated).year())
        }
    }
}
