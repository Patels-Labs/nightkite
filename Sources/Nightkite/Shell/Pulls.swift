// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

extension Pull {
    static let symbol = "arrow.triangle.pull"
    var when: Date { Date(timeIntervalSince1970: TimeInterval(at)) }
}

extension Daemon {
    /// A pull request as last heard of, from its own tab or from the list.
    func pull(_ key: PullKey) -> Pull? {
        pullDetails[key]?.value?.pull ?? pulls[key.folder]?.value?.list.first { $0.number == key.number }
    }
}

/// Asks GitHub while a view is on show in a window that's in front: as it comes, then every minute.
private struct Looking: ViewModifier {
    let asked: Date
    let ask: () -> Void
    @Environment(\.controlActiveState) private var window

    func body(content: Content) -> some View {
        let inFront = window != .inactive || Snapshot.path != nil
        content.task(id: inFront) {
            // Moments after the last look, wait: going back and forth between two views isn't a reason to ask.
            var wait = max(0, 10 - Date.now.timeIntervalSince(asked))
            while inFront, (try? await Task.sleep(for: .seconds(wait))) != nil {
                // A window can be in front behind a locked screen, with nobody looking.
                if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool != true { ask() }
                wait = 60
            }
        }
    }
}

/// The folder's pull requests on GitHub, those that wait on you first.
struct PullsView: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    /// The one the arrows have reached.
    @State private var chosen: Int?
    @FocusState private var focused: Bool

    var body: some View {
        let heard = daemon.pulls[folder.id]
        let groups = Self.groups(heard)
        ZStack {
            if let need = heard?.need {
                Connect(daemon: daemon, folder: folder.id, need: need, asking: heard?.asking == true) { daemon.askPulls(folder.id) }
            } else if let list = heard?.value {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.s20) {
                            // Over the first heading; or alone, over nothing.
                            if groups.isEmpty { fresh(heard).frame(maxWidth: .infinity, alignment: .trailing) }
                            ForEach(groups, id: \.0) { group, pulls in
                                TileGroup(group.rawValue) {
                                    ForEach(pulls) { p in
                                        PullRow(pull: p, chosen: chosen == p.number) { open(p.number) }.id(p.number)
                                    }
                                }
                                .overlay(alignment: .topTrailing) { if group == groups.first?.0 { fresh(heard) } }
                            }
                            let more = list.open - list.list.count { $0.state != .merged }
                            if more > 0, let url = URL(string: (heard?.github ?? "") + "/pulls") {
                                Button("\(more.formatted()) More on GitHub") { NSWorkspace.shared.open(url) }.quietButton(small: true).padding(.horizontal, Space.s12)
                            }
                        }
                        .padding(EdgeInsets(top: Space.s4, leading: Space.s20, bottom: Space.s20, trailing: Space.s20))
                    }
                    .onChange(of: chosen) { if let chosen { scroll.scrollTo(chosen) } }
                }
                if groups.isEmpty { Text("No pull requests are open.").font(NightFont.body.font).foregroundStyle(.secondary) }
            } else if let problem = heard?.problem {
                VStack(spacing: Space.s12) {
                    Text(problem).font(NightFont.body.font).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 400)
                    Button("Try Again") { daemon.askPulls(folder.id) }.quietButton().disabled(heard?.asking == true)
                }
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Reading the pull requests")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 88)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { move(1, groups) }
        .onKeyPress(.upArrow) { move(-1, groups) }
        .onKeyPress(.return) {
            guard let chosen else { return .ignored }
            open(chosen)
            return .handled
        }
        .onAppear { focused = true }
        .modifier(Looking(asked: heard?.asked ?? .distantPast) { daemon.askPulls(folder.id) })
    }

    private func open(_ number: Int) { workspace.openPull(.init(folder: folder.id, number: number)) }

    private func move(_ by: Int, _ groups: [(Pull.Group, [Pull])]) -> KeyPress.Result {
        let all = groups.flatMap(\.1)
        guard !all.isEmpty else { return .ignored }
        let i = all.firstIndex { $0.number == chosen }.map { $0 + by } ?? (by > 0 ? 0 : all.count - 1)
        if all.indices.contains(i) {
            chosen = all[i].number
            announce("\(all[i].title), \(i + 1) of \(all.count)")
        }
        return .handled
    }

    private static func groups(_ heard: Daemon.Heard<(open: Int, list: [Pull])>?) -> [(Pull.Group, [Pull])] {
        guard let heard, let list = heard.value?.list else { return [] }
        let by = Dictionary(grouping: list) { $0.group(me: heard.me) }
        return Pull.Group.allCases.compactMap { g in by[g].map { (g, $0) } }
    }

    private func fresh(_ heard: Daemon.Heard<(open: Int, list: [Pull])>?) -> some View {
        Freshness(at: heard?.at ?? .now, asking: heard?.asking == true, problem: heard?.problem) { daemon.askPulls(folder.id) }
    }
}

/// How old what's on show is, and a button that asks again.
private struct Freshness: View {
    let at: Date
    let asking: Bool
    let problem: String?
    let ask: () -> Void

    var body: some View {
        HStack(spacing: Space.s4) {
            TimelineView(.everyMinute) { _ in
                let ago = at.nightAgo
                Text(asking ? "Updating" : problem != nil ? "Couldn’t update" : ago == "now" ? "Updated just now" : "Updated \(ago) ago").nightText(.footnote).help(problem ?? "")
            }
            Button(action: ask) {
                Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: asking && !Motion.reduced)
            }
            .buttonStyle(GlyphButtonStyle(width: Height.h24, height: Height.h24))
            .disabled(asking)
            .help("Ask GitHub again")
            .accessibilityLabel("Update")
        }
        .frame(height: 16)  // the heading's, so the button's room doesn't push the tile down
        .padding(.trailing, Space.s8)
    }
}

private struct PullRow: View {
    let pull: Pull
    let chosen: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: Space.s12) {
                Image(systemName: pull.state == .merged ? "arrow.triangle.merge" : Pull.symbol).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(pull.state == .draft ? .tertiary : .secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(pull.title).fontWeight(.semibold).lineLimit(1)
                    Text(detail).nightText(.footnote).lineLimit(1)
                }
                Spacer(minLength: Space.s8)
                if pull.state != .merged, let c = pull.checks { ChecksNote(checks: c).frame(width: 80, alignment: .leading) }
                Text("\(Text("+\(pull.added)").foregroundStyle(Diff.added)) \(Text("−\(pull.removed)").foregroundStyle(Diff.removed))")
                    .font(.system(size: 11, design: .monospaced)).lineLimit(1).frame(width: 96, alignment: .trailing)
            }
            .nightText(.body)
            .padding(.horizontal, Space.s12)
            .frame(height: 48)
        }
        .buttonStyle(RowButtonStyle(selected: chosen, radius: Radius.md))
        .padding(.horizontal, Space.s4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([pull.title, detail, pull.state == .merged ? nil : pull.checks.map(ChecksNote.words)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, open)
        .contextMenu { Button("Copy Number") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("#\(pull.number)", forType: .string) } }
    }

    private var detail: String {
        ["#\(pull.number)", pull.author, pull.fork ? "from a fork" : nil, pull.state == .draft ? "Draft" : nil,
         pull.conflicts ? "Conflicts with \(pull.base)" : nil,
         pull.state == .merged ? pull.merger.map { "Merged by \($0)" } : pull.verdict == .changes ? "Changes requested" : pull.verdict == .approved ? "Approved" : nil,
         pull.when.nightAgo].compactMap { $0 }.joined(separator: " · ")
    }
}

/// How a pull request's checks stand, in a word: what's failing, or still running, or that they passed.
private struct ChecksNote: View {
    let checks: Pull.Checks

    var body: some View {
        HStack(spacing: Space.s4) {
            CheckGlyph(state: checks.failed > 0 ? .failed : checks.running > 0 ? .running : .passed)
            Text(checks.failed > 0 ? "\(checks.failed) failing" : checks.running > 0 ? "Running" : "Passed").nightText(.footnote).lineLimit(1)
        }
    }

    static func words(_ c: Pull.Checks) -> String {
        c.failed > 0 ? "\(c.failed) \(c.failed == 1 ? "check" : "checks") failing" : c.running > 0 ? "checks running" : "checks passed"
    }
}

private struct CheckGlyph: View {
    let state: PullDetail.Check.State

    var body: some View {
        let symbol = switch state { case .failed: "xmark.circle"; case .running: "circle.dotted"; case .passed: "checkmark.circle"; case .skipped: "minus.circle" }
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(state == .failed ? AnyShapeStyle(Diff.removed) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

/// `gh` isn't there, or isn't signed in: what to do about it, which happens in a terminal, in your hands.
private struct Connect: View {
    let daemon: Daemon
    let folder: UInt32
    let need: GhNeed
    let asking: Bool
    let check: () -> Void
    @State private var failed = false

    var body: some View {
        let command = need == .install ? "brew install gh" : "gh auth login"
        VStack(spacing: Space.s12) {
            Image(systemName: Pull.symbol).font(.system(size: 36)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(need == .install ? "Install gh to see pull requests" : "Sign in to see pull requests").nightText(.title).accessibilityAddTraits(.isHeader)
            Text("Nightkite reads GitHub through its command line tool, gh, with your own sign-in. It never sees your password or token, and asks GitHub only while you’re looking at pull requests.")
                .font(NightFont.body.font).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
            Text(command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .padding(.horizontal, Space.s16).frame(height: Height.h36).tileSurface()
            HStack(spacing: Space.s8) {
                Button(asking ? "Checking" : "Check Again", action: check).quietButton().disabled(asking)
                Button(need == .install ? "Install in Terminal" : "Sign In in Terminal") {
                    Task { failed = !(await daemon.runInTerminal(command, folder: folder, title: need == .install ? "Install gh" : "Sign in to GitHub")) }
                }
                .prominentButton()
            }
            if failed { InlineError("Couldn’t open a terminal") }
            if need == .install {
                LinkText(text: inlineMarkdown("No Homebrew? Get it from [cli.github.com](https://cli.github.com). History works without it.")).nightText(.footnote).tint(Ink.ink.color)
            } else {
                Text("History works without it.").nightText(.footnote)
            }
        }
        .frame(width: 400)
    }
}

/// A pull request in a tab of its own: what's said about it, what it changes, its commits.
struct PullView: View {
    let daemon: Daemon
    let workspace: Workspace
    let key: Daemon.PullKey
    @FocusState private var focused: Bool
    @State private var scroll = ScrollPosition()
    @State private var offset = Offset()

    /// Where the conversation or the commits are scrolled to, and how far they go. Not observed: it changes every frame.
    fileprivate final class Offset { var y: CGFloat = 0, end: CGFloat = 0 }

    private var tab: String { Workspace.pull(key) }
    private var shown: Workspace.PullView { workspace.pullViews[tab] ?? .init() }

    var body: some View {
        let heard = daemon.pullDetails[key], detail = heard?.value
        VStack(alignment: .leading, spacing: Space.s12) {
            if let pull = daemon.pull(key) { header(pull, detail, heard) }
            if let detail {
                switch shown.part {
                case .conversation: Conversation(detail: detail, github: github, key: key, show: show).modifier(Paged(scroll: $scroll, offset: offset))
                case .changes: changes(detail)
                case .commits: commits(detail, github).modifier(Paged(scroll: $scroll, offset: offset))
                }
            } else if let need = heard?.need {
                Connect(daemon: daemon, folder: key.folder, need: need, asking: heard?.asking == true) { daemon.askPull(key) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let problem = heard?.problem {
                failed(problem)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Reading the pull request")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 92)
        // Anyone can write in a pull request, and a link there opens in the browser or not at all.
        .environment(\.openURL, OpenURLAction {
            if ["http", "https"].contains($0.scheme?.lowercased()) { return .systemAction }
            // To a file or a heading, which only its page there can follow.
            if $0.scheme == nil, let page { NSWorkspace.shared.open(page) }
            return .discarded
        })
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.space) {
            guard shown.part != .changes else { return .ignored }
            page(500)
            return .handled
        }
        .onKeyPress(keys: [.return]) { press in
            guard press.modifiers.contains(.command), let page else { return .ignored }
            NSWorkspace.shared.open(page)
            return .handled
        }
        .onAppear { focused = true }
        .modifier(Looking(asked: heard?.asked ?? .distantPast) { daemon.askPull(key) })
    }

    private var page: URL? {
        github.isEmpty ? nil : URL(string: "\(github)/pull/\(key.number)")
    }

    // From the list until its own answer comes.
    private var github: String { [daemon.pullDetails[key]?.github, daemon.pulls[key.folder]?.github].compactMap(\.self).first { !$0.isEmpty } ?? "" }
    private var me: String { [daemon.pullDetails[key]?.me, daemon.pulls[key.folder]?.me].compactMap(\.self).first { !$0.isEmpty } ?? "" }

    private func show(_ path: String) { workspace.pullViews[tab] = .init(part: .changes, file: path) }

    /// The keys scroll too, though the list isn't what has them.
    private func page(_ by: CGFloat) { scroll.scrollTo(y: min(max(0, offset.y + by), offset.end)) }

    /// The next file, while the changes show; else a little further down.
    private func move(_ by: Int) -> KeyPress.Result {
        guard let detail = daemon.pullDetails[key]?.value else { return .ignored }
        guard shown.part == .changes else {
            page(CGFloat(by) * 60)
            return .handled
        }
        let files = detail.files?.files ?? []
        let i = (files.firstIndex { $0.path == shown.file } ?? 0) + by
        if files.indices.contains(i) { show(files[i].path) }
        return .handled
    }

    private func header(_ p: Pull, _ d: PullDetail?, _ heard: Daemon.Heard<PullDetail>?) -> some View {
        HStack(alignment: .top, spacing: Space.s12) {
            VStack(alignment: .leading, spacing: Space.s4) {
                Text(p.title).nightText(.title).lineLimit(2).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                Text(meta(p, d)).font(NightFont.body.font).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if d != nil, let heard { Freshness(at: heard.at, asking: heard.asking, problem: heard.problem) { daemon.askPull(key) }.fixedSize().padding(.top, 6) }
            if let page {
                Button { NSWorkspace.shared.open(page) } label: { Label("GitHub", systemImage: "arrow.up.right.square") }
                    .quietButton()
                    .help("Open it on GitHub ⌘↩")
                    .accessibilityLabel("Open on GitHub")
            }
        }
        .padding(.horizontal, 28)
    }

    private func meta(_ p: Pull, _ d: PullDetail?) -> String {
        let commits = d.map { $0.commits == 1 ? "1 commit" : "\($0.commits.formatted()) commits" } ?? "commits"
        func who(_ login: String) -> String { login == me ? "You" : login }
        switch p.state {
        case .merged: return "\(who(p.merger ?? p.author)) merged \(commits) into \(p.base) from \(p.head) · \(p.when.nightAgo)"
        case .closed: return "Closed without merging \(commits) into \(p.base) from \(p.head)"
        case .open, .draft:
            return "\(who(p.author)) \(p.author == me ? "want" : "wants") to merge \(commits) into \(p.base) from \(p.head)" + (p.state == .draft ? " · Draft" : "") + (p.conflicts ? " · Conflicts with \(p.base)" : "")
        }
    }

    private func failed(_ problem: String) -> some View {
        VStack(spacing: Space.s12) {
            Text(problem).font(NightFont.body.font).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 400)
            Button("Try Again") { daemon.askPull(key) }.quietButton().disabled(daemon.pullDetails[key]?.asking == true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func changes(_ d: PullDetail) -> some View {
        let files = d.files?.files ?? []
        if let file = files.first(where: { $0.path == shown.file }) ?? files.first {
            let said = d.comments.filter { $0.path == file.path }
            FileDiffPane(daemon: daemon, key: .init(folder: key.folder, path: file.path, commit: d.hash, old: file.old, pull: key.number), file: file) { line in
                ForEach(Array(said.enumerated()), id: \.offset) { _, c in
                    if c.isOn(line) {
                        CommentWords(comment: c)
                            .font(.system(size: 13))
                            .padding(.horizontal, Space.s12).padding(.vertical, Space.s8)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                            .padding(EdgeInsets(top: Space.s4, leading: 56, bottom: Space.s4, trailing: Space.s12))
                    }
                }
            }
            .padding(EdgeInsets(top: 0, leading: Space.s8, bottom: Space.s8, trailing: Space.s8))
        } else if d.files == nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Reading the files")
        } else if let problem = d.files?.problem {
            failed(problem)
        } else {
            Text("It changes no files.").font(NightFont.body.font).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func commits(_ d: PullDetail, _ github: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s8) {
                if d.commits > d.log.count { Text("The latest \(d.log.count) of \(d.commits.formatted())").nightText(.footnote).padding(.horizontal, Space.s12) }
                LazyVStack(spacing: 0) {
                    ForEach(d.log, id: \.hash) { c in
                        Button { if let u = URL(string: "\(github)/pull/\(key.number)/commits/\(c.hash)") { NSWorkspace.shared.open(u) } } label: {
                            HStack(spacing: Space.s8) {
                                Text(c.hash.prefix(7)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                                Text(c.subject).lineLimit(1)
                                Spacer(minLength: Space.s8)
                                Text("\(c.author) · \(Date(timeIntervalSince1970: TimeInterval(c.at)).nightAgo)").nightText(.footnote).lineLimit(1).layoutPriority(1)
                            }
                            .nightText(.body)
                            .padding(.horizontal, Space.s12)
                            .frame(height: 34)
                        }
                        .buttonStyle(HoverButtonStyle(radius: Radius.md))
                        .help("Open it on GitHub")
                        .accessibilityHint("Opens it on GitHub")
                    }
                }
                .padding(Space.s4)
                .tileSurface()
            }
            .padding(EdgeInsets(top: 0, leading: Space.s20, bottom: Space.s20, trailing: Space.s20))
        }
    }
}

private struct Paged: ViewModifier {
    @Binding var scroll: ScrollPosition
    let offset: PullView.Offset

    func body(content: Content) -> some View {
        content.scrollPosition($scroll).onScrollGeometryChange(for: [CGFloat].self) { [$0.contentOffset.y, $0.contentSize.height - $0.containerSize.height] } action: { _, now in
            (offset.y, offset.end) = (now[0], max(0, now[1]))
        }
    }
}

/// What a pull request says it does, how its checks went, and what people said.
private struct Conversation: View {
    let detail: PullDetail
    let github: String
    let key: Daemon.PullKey
    let show: (String) -> Void
    @State private var allChecks = false
    @State private var texts = Texts()

    /// What's been read of each text, so drawing again doesn't read them all again.
    private final class Texts {
        private var read: [String: [PullText]] = [:]
        func callAsFunction(_ s: String) -> [PullText] {
            if let r = read[s] { return r }
            let r = PullText.read(s)
            read[s] = r
            return r
        }
    }

    /// A tile's rows. Each is laid out only as it's scrolled to: a long comment in one piece would drop frames as it came in.
    private enum Piece { case by(String), on(PullDetail.Comment), part(PullText), none }

    private func pieces(_ c: PullDetail.Comment) -> [Piece] {
        [.on(c)] + texts(c.body).map(Piece.part) + (c.replies ?? []).flatMap { r in
            [.by("\(r.author) · \(Date(timeIntervalSince1970: TimeInterval(r.at)).nightAgo)")] + texts(r.body).map(Piece.part)
        } + (c.more.map { [.by("\($0.formatted()) more on GitHub")] } ?? [])
    }

    private func tile(_ pieces: [Piece], gap: CGFloat = 0) -> some View {
        ForEach(Array(pieces.enumerated()), id: \.offset) { i, p in
            let first = i == 0, last = i == pieces.count - 1
            let top = if first { Space.s12 } else if case .by = p { Space.s12 } else if i > 0, case .part = pieces[i - 1] { Space.s8 } else { Space.s4 }
            Group {
                switch p {
                case let .by(who): Text(who).nightText(.footnote)
                case let .on(c): CommentHead(comment: c, show: show)
                case let .part(t): PullWords(parts: [t])
                case .none: Text("No description.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: top, leading: Space.s16, bottom: last ? Space.s12 : 0, trailing: Space.s16))
            .background(Surface.tile)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: first ? Radius.md : 0, bottomLeadingRadius: last ? Radius.md : 0,
                                              bottomTrailingRadius: last ? Radius.md : 0, topTrailingRadius: first ? Radius.md : 0, style: .continuous))
            .padding(.top, first ? gap : 0)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let words = texts(detail.body)
                tile([.by("\(detail.pull.author) · \(Date(timeIntervalSince1970: TimeInterval(detail.opened)).nightAgo)")] + (words.isEmpty ? [.none] : words.map(Piece.part)))
                if !detail.checks.isEmpty { checks.padding(.top, Space.s16) }
                if !detail.comments.isEmpty || detail.earlier > 0 {
                    Text("Comments").nightText(.headline).padding(.horizontal, Space.s12).padding(.top, Space.s16).accessibilityAddTraits(.isHeader)
                    if detail.earlier > 0, let url = URL(string: "\(github)/pull/\(key.number)") {
                        Button("\(detail.earlier.formatted()) Earlier on GitHub") { NSWorkspace.shared.open(url) }.quietButton(small: true).padding(.horizontal, Space.s12).padding(.top, 6)
                    }
                    // By its place among all of them, so it stays itself when a new one pushes the first out.
                    ForEach(Array(zip(detail.earlier..., detail.comments)), id: \.0) { _, c in tile(pieces(c), gap: 6) }
                }
            }
            .nightText(.body)
            .padding(EdgeInsets(top: 0, leading: Space.s20, bottom: Space.s20, trailing: Space.s20))
        }
    }

    /// All of them, or when that's a long list, the ones that want looking at.
    private var checks: some View {
        let short = detail.checks.filter { $0.state == .failed || $0.state == .running }
        let all = allChecks || detail.checks.count <= 8
        let c = detail.pull.checks, unread = max(0, (c.map { $0.passed + $0.failed + $0.running } ?? 0) - detail.checks.count { $0.state != .skipped })
        return TileGroup("Checks") {
            ForEach(Array((all ? detail.checks : short).enumerated()), id: \.offset) { _, c in check(c) }
            if !all {
                let rest = detail.checks.count - short.count
                Button { withAnimation(Motion.smooth.animation) { allChecks = true } } label: {
                    HStack(spacing: Space.s8) {
                        CheckGlyph(state: .passed)
                        Text(short.isEmpty && unread == 0 ? "All \(rest) passed or were skipped" : "\(rest) more passed or were skipped")
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, Space.s12).frame(height: 34)
                }
                .buttonStyle(HoverButtonStyle(radius: Radius.md))
                .padding(.horizontal, Space.s4)
                .accessibilityHint("Shows them all")
            }
            if unread > 0 { Text("\(unread.formatted()) more on GitHub").nightText(.footnote).padding(.horizontal, Space.s16).padding(.vertical, Space.s8) }
        }
    }

    private func check(_ c: PullDetail.Check) -> some View {
        let url = c.url.flatMap(URL.init).flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil }
        let state = switch c.state { case .failed: "failed"; case .running: "running"; case .passed: "passed"; case .skipped: "skipped" }
        let note = c.detail.flatMap { $0.isEmpty ? nil : $0 } ?? c.secs.map(Self.took) ?? (c.state == .passed ? "" : state.capitalized)
        return Button { if let url { NSWorkspace.shared.open(url) } } label: {
            HStack(spacing: Space.s8) {
                CheckGlyph(state: c.state)
                Text(c.name).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: Space.s8)
                Text(note).nightText(.footnote).lineLimit(1)
            }
            .padding(.horizontal, Space.s12).frame(height: 34)
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.md))
        .disabled(url == nil)
        .padding(.horizontal, Space.s4)
        .help(url == nil ? "" : "Open its log")
        .accessibilityLabel([c.name, state, note.lowercased() == state ? "" : note].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private static func took(_ s: Int) -> String { s < 60 ? "\(s) s" : s < 3600 ? "\(s / 60) min" : "\(s / 3600) h \(s % 3600 / 60) min" }
}

/// Who wrote a comment, and when. `show` takes you to the file it's on.
private struct CommentHead: View {
    let comment: PullDetail.Comment
    var show: ((String) -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Text(who).nightText(.footnote)
            if let show, let path = comment.path {
                Text(" on ").nightText(.footnote)
                Button { show(path) } label: {
                    Text(comment.line.map { "\(path):\($0)" } ?? path).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.ink.color).lineLimit(1).truncationMode(.head)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .help("Show the file’s changes")
            }
        }
    }

    private var who: String {
        [comment.verdict.map { "\(comment.author) \($0 == .approved ? "approved" : "asked for changes")" } ?? comment.author,
         Date(timeIntervalSince1970: TimeInterval(comment.at)).nightAgo,
         comment.resolved ? "resolved" : nil, comment.outdated ? "outdated" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A comment and its replies.
private struct CommentWords: View {
    let comment: PullDetail.Comment

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            CommentHead(comment: comment)
            if !comment.body.allSatisfy(\.isWhitespace) { PullWords(text: comment.body) }
            ForEach(Array((comment.replies ?? []).enumerated()), id: \.offset) { _, r in
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text("\(r.author) · \(Date(timeIntervalSince1970: TimeInterval(r.at)).nightAgo)").nightText(.footnote)
                    PullWords(text: r.body)
                }
                .padding(.top, Space.s8)
            }
            if let more = comment.more { Text("\(more.formatted()) more on GitHub").nightText(.footnote).padding(.top, Space.s8) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// Someone's words on GitHub. Their pictures load only when you ask for them: loading one tells its server you looked.
private struct PullWords: View {
    let parts: [PullText]

    init(text: String) { parts = PullText.read(text) }
    init(parts: [PullText]) { self.parts = parts }

    var body: some View { Parts(parts: parts) }

    private struct Parts: View {
        let parts: [PullText]

        var body: some View {
            VStack(alignment: .leading, spacing: Space.s8) {
                ForEach(Array(parts.prefix(100).enumerated()), id: \.offset) { _, p in
                    switch p {
                    case let .words(t): MarkdownView(text: t, chat: true)
                    case let .table(rows): Table(rows: rows)
                    case let .image(alt, url): Picture(alt: alt, url: url).id(url)  // another address is asked about again
                    case let .fold(title, inside): Fold(title: title, parts: inside).id(title)
                    }
                }
                if parts.count > 100 { Text("The rest is on GitHub.").nightText(.footnote) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct Table: View {
        let rows: [[String]]

        var body: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .topLeading, horizontalSpacing: Space.s16, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                LinkText(text: inlineMarkdown(cell)).fontWeight(i == 0 ? .semibold : .regular).frame(maxWidth: 360, alignment: .leading)
                            }
                        }
                        if i == 0 { Divider() }
                    }
                }
                .textSelection(.enabled)
                .tint(Ink.ink.color)
            }
        }
    }

    private struct Fold: View {
        let title: String
        let parts: [PullText]
        @State private var open = false

        var body: some View {
            VStack(alignment: .leading, spacing: Space.s8) {
                Button { withAnimation(Motion.smooth.animation) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).rotationEffect(.degrees(open ? 90 : 0))
                        Text(inlineMarkdown(title)).multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 6).frame(minHeight: Height.h24)
                }
                .buttonStyle(HoverButtonStyle(radius: Radius.xs))
                .padding(.leading, -6)
                .accessibilityValue(open ? "open" : "closed")
                if open { AnyView(Parts(parts: parts)).padding(.leading, Space.s16).transition(.opacity) }  // AnyView: it holds itself
            }
        }
    }

    private struct Picture: View {
        let alt: String
        let url: URL
        @State private var shown = false

        var body: some View {
            if shown {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit().frame(maxWidth: 640, maxHeight: 480, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                            .accessibilityLabel(alt.isEmpty ? "Picture" : alt)
                    } else if phase.error != nil {
                        chip("Couldn’t load it. Open in the browser", "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                    } else {
                        ProgressView().controlSize(.small).frame(height: Height.h28).accessibilityLabel("Loading the picture")
                    }
                }
            } else {
                chip(alt.isEmpty || alt.lowercased() == "image" ? "Show picture" : "Show picture: \(alt)", "photo") { shown = true }
                    .help("From \(url.host() ?? "")")
            }
        }

        private func chip(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
            Button(action: action) { Label(title, systemImage: symbol).lineLimit(1).truncationMode(.middle) }.quietButton(small: true)
        }
    }
}

/// The right column beside a pull request, in place of the files: the branch it comes from and the files it changes.
struct PullPanel: View {
    let daemon: Daemon
    let workspace: Workspace
    let key: Daemon.PullKey

    var body: some View {
        let tab = Workspace.pull(key), shown = workspace.pullViews[tab] ?? .init()
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.s4) {
                Text("#\(String(key.number))").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if let p = daemon.pull(key) {
                    Text("\(p.head) → \(p.base)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2).help("\(p.head) → \(p.base)")
                        .accessibilityLabel("From \(p.head) into \(p.base)")
                }
            }
            .nightText(.body)
            .textSelection(.enabled)
            .padding(.horizontal, Space.s12)
            .padding(.top, 18)
            if let d = daemon.pullDetails[key]?.value {
                let files = d.files?.files ?? []
                Text(d.files == nil ? "Reading the files" : d.files?.problem != nil ? "Couldn’t read the files" : files.count == 1 ? "1 file changed" : "\(files.count.formatted()) files changed" + (d.files?.truncated == true ? ", and more" : ""))
                    .nightText(.footnote).padding(.horizontal, Space.s12).frame(height: Height.h28).padding(.top, Space.s8)
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(files, id: \.path) { f in
                                ChangedFileRow(file: f, shown: shown.part == .changes && f.path == (shown.file ?? files.first?.path)) {
                                    workspace.pullViews[tab] = .init(part: .changes, file: f.path)
                                }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: shown.file) { if let f = shown.file { scroll.scrollTo(f) } }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s8)
        .padding(.bottom, Space.s8)
    }
}
