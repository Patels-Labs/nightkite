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
                CommitDiffPane(daemon: daemon, key: .init(folder: folder.id, path: file.path, commit: hash, old: file.old), file: file)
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
        .onKeyPress(.return) {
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
        let g = log.graph
        let chosen = workspace.commit.flatMap(g.row)
        let brought = chosen.map { g.brought(by: $0).rows } ?? []
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(g.commits.enumerated()), id: \.element.hash) { i, c in
                        CommitRow(graph: g, row: i, chosen: i == chosen, inked: i == chosen || brought.contains(i),
                                  brought: brought.contains(i), lit: g.crossing[i].filter { brought.contains(g.edges[$0].child) || g.edges[$0].child == chosen && g.edges[$0].merged }) {
                            workspace.commit = c.hash
                            focused = true
                        }
                    }
                    if log.more {
                        Text("Older commits aren’t shown: these are the latest \(g.commits.count.formatted()).").nightText(.footnote).padding(Space.s12)
                    }
                }
            }
            .scrollIndicators(.automatic)
            .onChange(of: workspace.commit) { _, hash in if let hash { scroll.scrollTo(hash) } }  // only as far as it takes
            .onAppear { if let hash = workspace.commit { scroll.scrollTo(hash) } }  // back from a file
        }
    }
}

private struct CommitRow: View {
    let graph: CommitGraph
    let row: Int
    let chosen: Bool
    /// Its dot is in ink: it's the chosen one, or the chosen merge brought it in.
    let inked: Bool
    /// The chosen merge brought it in: ink says so to the eye, this to VoiceOver.
    let brought: Bool
    /// The lines through this row that are in ink.
    let lit: [Int]
    let choose: () -> Void

    var body: some View {
        let c = graph.commits[row], refs = c.shownRefs
        let when = Date(timeIntervalSince1970: TimeInterval(c.at))
        Button(action: choose) {
            HStack(spacing: Space.s8) {
                ForEach(refs.prefix(3), id: \.self) { RefTag(ref: $0) }
                if refs.count > 3 { Text("+\(refs.count - 3)").nightText(.footnote).help(refs.dropFirst(3).map(\.name).joined(separator: ", ")) }
                Text(c.subject).fontWeight(chosen ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: Space.s8)
                Text(c.author).nightText(.footnote).lineLimit(1).frame(width: 96, alignment: .leading)
                Text(when.nightAgo).nightText(.footnote).monospacedDigit().lineLimit(1).frame(width: 64, alignment: .trailing)
            }
            .nightText(.body)
            .padding(.leading, GraphLine.gutter(graph.width))
            .padding(.trailing, Space.s12)
            .frame(height: GraphLine.height)
            .background(alignment: .topLeading) { lines(c) }
        }
        .buttonStyle(RowButtonStyle(selected: chosen, radius: Radius.smMax))
        .contextMenu {
            Button("Copy Commit Hash") { copy(c.hash) }
            Button("Copy Message") { copy(c.subject) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([c.subject, c.parents.count > 1 ? "merge" : nil, c.author, when.nightAgo] + refs.map { "\($0.kind == .tag ? "tag" : "branch") \($0.name)\($0.head ? ", checked out" : "")" } + [brought ? "brought in by the chosen merge" : nil]).compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, choose)
    }

    private func lines(_ c: Commit) -> some View {
        ZStack(alignment: .topLeading) {
            GraphLine(edges: graph.crossing[row].map { graph.edges[$0] }, row: row, end: graph.commits.count)
                .stroke(.tertiary, lineWidth: 1.5)
            // Their own views, so each fades in and out as the choice moves.
            ForEach(lit, id: \.self) { i in
                GraphLine(edges: [graph.edges[i]], row: row, end: graph.commits.count)
                    .stroke(Ink.ink.color, lineWidth: 2.5)
                    .transition(.opacity)
            }
            let color = inked ? Ink.ink.color : Color(nsColor: .systemGray)
            Group {
                if c.parents.count > 1 {  // a merge is a ring
                    Circle().fill(Surface.content).strokeBorder(color, lineWidth: 2).frame(width: 10, height: 10)
                } else {
                    Circle().fill(color).frame(width: 8, height: 8)
                }
            }
            .position(x: GraphLine.x(graph.lanes[row]), y: GraphLine.height / 2)
        }
        .clipped()
        .animation(Motion.quick.animation, value: lit)
        .animation(Motion.quick.animation, value: inked)
        .accessibilityHidden(true)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The part of some lines that one row shows. A line leaves its commit, bends into its lane, and bends again into its
/// parent's; only this row's piece is drawn, as a line can be thousands of rows long.
private struct GraphLine: Shape {
    let edges: [CommitGraph.Edge]
    let row: Int
    /// How many rows there are: a line to an older commit runs off the last.
    let end: Int

    static let height: CGFloat = 32
    private static let bend: CGFloat = 28
    /// ponytail: lanes past the tenth share its place, so a repository with hundreds of open branches keeps its words on
    /// screen; scroll the graph sideways if people need to tell those apart.
    private static let most = 10

    static func x(_ lane: Int) -> CGFloat { 14 + 18 * CGFloat(min(lane, most - 1)) }
    static func gutter(_ width: Int) -> CGFloat { max(64, x(width - 1) + 14) }

    func path(in _: CGRect) -> Path {
        var p = Path()
        var through: Set<CGFloat> = []  // lines that share a lane are drawn once
        func curve(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) {
            guard y1 > 0, y0 < Self.height else { return }
            p.move(to: CGPoint(x: x0, y: y0))
            p.addCurve(to: CGPoint(x: x1, y: y1), control1: CGPoint(x: x0, y: (y0 + y1) / 2), control2: CGPoint(x: x1, y: (y0 + y1) / 2))
        }
        for e in edges {
            var top = CGFloat(e.child - row) * Self.height + Self.height / 2
            var bottom = e.parent.map { CGFloat($0 - row) * Self.height + Self.height / 2 } ?? CGFloat(end - row) * Self.height
            let (from, run, to) = (Self.x(e.from), Self.x(e.run), Self.x(e.to))
            if from != run, run != to, bottom - top < 2 * Self.bend {  // no room for two bends
                curve(from, top, to, bottom)
                continue
            }
            if from != run {
                curve(from, top, run, min(top + Self.bend, bottom))
                top += Self.bend
            }
            if run != to {
                curve(run, bottom - Self.bend, to, bottom)
                bottom -= Self.bend
            }
            (top, bottom) = (max(top, 0), min(bottom, Self.height))
            guard top < bottom else { continue }
            if top == 0, bottom == Self.height, !through.insert(run).inserted { continue }
            p.move(to: CGPoint(x: run, y: top))
            p.addLine(to: CGPoint(x: run, y: bottom))
        }
        return p
    }
}

/// A branch or tag, on the commit it points at. The branch that's checked out is semibold.
private struct RefTag: View {
    let ref: GitRef

    var body: some View {
        HStack(spacing: Space.s4) {
            Image(systemName: ref.kind == .tag ? "tag" : "arrow.triangle.branch").font(.system(size: 9)).foregroundStyle(.secondary)
            Text(ref.name).font(.system(size: 11, weight: ref.head ? .semibold : .regular, design: .monospaced)).lineLimit(1).truncationMode(.middle)
        }
        .padding(.leading, 6)
        .padding(.trailing, Space.s8)
        .frame(maxWidth: 200)
        .frame(height: 20)
        .background(Color.primary.opacity(0.08), in: Capsule())
        .fixedSize(horizontal: ref.name.count < 24, vertical: true)
        .help(ref.head ? "\(ref.name), checked out" : ref.name)
    }
}

private extension Commit {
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
                            LazyVStack(spacing: 0) { ForEach(detail.files, id: \.self) { file($0) } }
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

    private func file(_ f: ChangedFile) -> some View {
        Button { workspace.commitFile = f } label: {
            HStack(spacing: Space.s8) {
                Text((f.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                LineCounts(file: f)
            }
            .nightText(.body)
            .padding(.horizontal, Space.s12)
            .frame(height: Height.h28)
        }
        .buttonStyle(RowButtonStyle(selected: workspace.commitFile == f))
        .help(f.old.map { "\(f.path)\nMoved from \($0)" } ?? f.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([f.path, f.old.map { "moved from \($0)" }, f.added.map { "\($0) added, \(f.removed ?? 0) removed" } ?? "not text"].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(workspace.commitFile == f ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.commitFile = f }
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

/// What a commit changed in one file: Review's diff, without the notes, as it's past changing.
private struct CommitDiffPane: View {
    let daemon: Daemon
    let key: Daemon.DiffKey
    let file: ChangedFile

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
                DiffLines(lines: lines, truncated: shown?.truncated == true) { DiffRow(line: $0) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tileSurface()
        .task(id: key) { daemon.showDiff(key) }
        .onDisappear { daemon.showDiff(nil) }
    }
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
