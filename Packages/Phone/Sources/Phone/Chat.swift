import Shuttle
import SwiftUI

/// A chat session: the whole conversation, as on the Mac (tool calls folded, edits with their diff, asks in place),
/// and the composer floating over it.
public struct ChatView: View {
    let remote: Remote
    let session: Session
    @State private var draft = ""
    @State private var failure: String?
    @State private var open: Set<UInt32> = []
    @State private var shut: Set<UInt32> = []
    @State private var scroll = ScrollPosition()
    @State private var following = true
    @State private var scrolling = false
    @State private var placed = false
    /// When this turn started: when you sent, or when it was found working.
    @State private var since: Date?
    @FocusState private var composing: Bool

    public init(remote: Remote, session: Session) {
        self.remote = remote
        self.session = session
    }

    private var folder: Folder? { remote.folder(session.folder) }
    /// Sending is for between turns; the Mac refuses it otherwise.
    private var canSend: Bool { session.state == .idle || session.state == .ended }

    public var body: some View {
        let items = remote.chats[session.id] ?? []
        let blocks = Block.from(items)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {  // not lazy: its height animates, so growth eases in
                if blocks.isEmpty && remote.chats[session.id] != nil {
                    Text("\(remote.name(of: session)) is ready in \(folder?.name ?? "this folder"). What should it do?")
                        .font(P.foot).foregroundStyle(P.secondary).frame(maxWidth: .infinity)
                }
                ForEach(blocks) { b in
                    block(b, last: b.id == blocks.last?.id)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
                // From the moment you send until it's done: it's thinking, and for how long.
                if let since, !runningShown(blocks) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).frame(width: 20, height: 20)
                        Text("Thinking")
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in Text(Block.took(ctx.date.timeIntervalSince(since))).monospacedDigit() }
                    }
                    .font(P.sub)
                    .foregroundStyle(P.secondary)
                    .accessibilityElement(children: .combine)
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.interactively)
        // Every change re-lays out under one spring, the scroll view's own placement included, so growth eases in.
        .animation(P.smooth, value: items)
        // Starts at the end, and glides to keep up as it grows (a snap reads as a jump), unless you've scrolled up.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollPosition($scroll)
        // Only your own scrolling stops it following: layout settling (the composer, a chat loading) leaves it at the end.
        .onScrollPhaseChange { _, phase, ctx in
            if phase == .interacting || phase == .decelerating { scrolling = true }
            if phase == .idle, scrolling {
                scrolling = false
                following = ctx.geometry.contentOffset.y >= Self.end(ctx.geometry) - 48
            }
        }
        .onScrollGeometryChange(for: CGFloat.self, of: Self.end) { old, end in
            guard following, end != old else { return }
            if placed { withAnimation(P.smooth) { scroll.scrollTo(y: end) } } else { scroll.scrollTo(y: end) }
            placed = !items.isEmpty
        }
        .onChange(of: session.state, initial: true) { _, now in
            if now == .working || now == .starting { since = since ?? .now } else { since = nil }
        }
        .background(P.ground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let plan = Block.plan(remote.chats[session.id] ?? [], working: session.state == .working) { PlanCard(todos: plan).transition(.move(edge: .bottom).combined(with: .opacity)) }
                composer
            }
            .animation(P.smooth, value: Block.plan(remote.chats[session.id] ?? [], working: session.state == .working))
        }
        // Already loaded, nothing changes to place it: once the composer has its room, go to the end.
        .task(id: session.id) {
            try? await Task.sleep(for: .milliseconds(60))
            guard !scrolling else { return }
            following = true
            scroll.scrollTo(edge: .bottom)
        }
        .onAppear { remote.follow(session.id) }
        .onDisappear { remote.unfollow(session.id) }
    }

    /// The offset that shows the end. (The container already leaves out the insets, the composer's among them.)
    private static func end(_ g: ScrollGeometry) -> CGFloat {
        max(-g.contentInsets.top, g.contentSize.height - g.containerSize.height - g.contentInsets.top)
    }

    @ViewBuilder private func block(_ b: Block, last: Bool) -> some View {
        switch b.kind {
        case let .user(text, sent):
            // Press and hold: when you sent it, then Copy, Edit (back into the reply box) and Send Again.
            Text(text)
                .font(P.body)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(P.fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contextMenu {
                    if let when = Block.when(sent) { Text(when) }
                    Button("Copy", systemImage: "doc.on.doc") {
                        #if os(iOS)
                        UIPasteboard.general.string = text
                        #else
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                        #endif
                    }
                    Button("Edit", systemImage: "pencil") { draft = draft.isEmpty ? text : draft + "\n" + text; composing = true }
                    Button("Send Again", systemImage: "arrow.clockwise") { send(again: text) }.disabled(!canSend)
                }
                .frame(maxWidth: 300, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("You\(Block.when(sent).map { ", \($0)" } ?? ""): \(text)")
        case let .text(text):
            Text(Self.markdown(text))
                .font(P.body)
                .lineSpacing(3)
                .contentTransition(.identity)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case let .tools(tools):
            Steps(tools: tools, folder: folder?.path, open: open.contains(b.id), running: last && session.state == .working) {
                withAnimation(P.smooth) { if open.remove(b.id) == nil { open.insert(b.id) } }
            }
        case let .edit(arg, diff, added, removed, failed):
            EditCard(file: Self.inFolder(arg, folder?.path), diff: diff, added: added, removed: removed, failed: failed, open: !shut.contains(b.id)) {
                withAnimation(P.smooth) { if shut.remove(b.id) == nil { shut.insert(b.id) } }
            }
        case let .ask(request, tool, title, arg):
            let words = askWords(tool: tool, arg: arg, folder: folder?.name)
            AskCard(title: title, why: words.why, arg: words.arg) { allow in
                await remote.answer(request, allow: allow, in: session.id)
            }
        case let .meta(text):
            Text(text).font(P.foot).foregroundStyle(P.secondary)
        case let .signIn(agent, _):
            Text("\(agent) needs you to sign in on your Mac. Then send your message again.").font(P.foot).foregroundStyle(P.secondary)
        }
    }

    /// Whether the last fold already shows what's running.
    private func runningShown(_ blocks: [Block]) -> Bool {
        guard case let .tools(t)? = blocks.last?.kind, let current = t.last else { return false }
        return current.result == nil
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(session.state == .ended ? "Message \(remote.name(of: session)) to pick up where it left off" : "Reply to \(remote.name(of: session))", text: $draft, axis: .vertical)
                .font(P.body)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($composing)
                .onSubmit { send() }
                .padding(.trailing, 10)
            HStack(spacing: 8) {
                if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed).lineLimit(2) }
                Spacer(minLength: 0)
                if canSend {
                    Button { send() } label: {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            .frame(width: P.target, height: P.target)
                            .background(P.ink, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
                    .accessibilityLabel("Send")
                } else {
                    Button {
                        Task { failure = await remote.interrupt(session.id) }
                    } label: {
                        RoundedRectangle(cornerRadius: 3).fill(P.card).frame(width: 12, height: 12)
                            .frame(width: P.target, height: P.target)
                            .background(Color.primary, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop \(remote.name(of: session))")
                }
            }
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 6, trailing: 6))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// Sends what's in the reply box, or `again` (a message sent before) without touching the box.
    private func send(again: String? = nil) {
        let text = (again ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        if again == nil { draft = "" }
        failure = nil
        following = true
        since = .now
        Task {
            if let m = await remote.send(text, to: session.id) {
                failure = m
                since = nil
                if again == nil { draft = draft.isEmpty ? text : text + "\n" + draft }  // give it back
            }
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// The path inside the folder, else the whole path.
    static func inFolder(_ file: String, _ folder: String?) -> String {
        guard let folder, file.hasPrefix(folder + "/") else { return file }
        return String(file.dropFirst(folder.count + 1))
    }
}

/// A run of tool calls under a line that says what they did and how long it took; what's running now shows under
/// it in words, with how long it's been going. A command opens to what it ran and the end of its output.
private struct Steps: View {
    let tools: [ChatItem.Tool]
    let folder: String?
    let open: Bool
    let running: Bool
    let toggle: () -> Void
    @State private var shown: Set<Int> = []

    var body: some View {
        let title = [Block.summary(tools), Block.duration(tools)].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 4) {
                    Text(title).lineLimit(2).multilineTextAlignment(.leading).contentTransition(.opacity)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(P.sub)
                .foregroundStyle(P.secondary)
                .frame(minHeight: P.target)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.offset) { i, t in row(t, shown: shown.contains(i)) { withAnimation(P.smooth) { if shown.remove(i) == nil { shown.insert(i) } } } }
                }
                .padding(.leading, 12)
                .transition(.opacity)
            } else if running, let current = tools.last, current.result == nil {
                live(current).id(tools.count).transition(.opacity)
            }
        }
    }

    /// The step running now: what it's doing, and for how long.
    private func live(_ current: ChatItem.Tool) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).frame(width: 20, height: 20)
            Text(Block.doing(current)).font(P.sub).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if current.at > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(Block.took(ctx.date.timeIntervalSince1970 - Double(current.at) / 1000)).monospacedDigit()
                }
                .font(P.foot).foregroundStyle(P.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func row(_ t: ChatItem.Tool, shown: Bool, toggle: @escaping () -> Void) -> some View {
        let opens = t.tool == "Bash" && !t.arg.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(Block.toolName(t.tool)).font(P.foot.weight(.semibold)).frame(width: 52, alignment: .leading).lineLimit(1)
                Group {
                    if t.tool == "Bash", !t.note.isEmpty { Text(t.note).font(P.foot) } else { Text(ChatView.inFolder(t.arg, folder)).font(P.monoSmall) }
                }
                .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(t.result ?? "").font(P.monoSmall).foregroundStyle(t.failed ? P.removed : P.secondary).lineLimit(1)
                if opens {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(P.secondary).rotationEffect(.degrees(shown ? 90 : 0))
                }
            }
            .frame(minHeight: P.target)
            .contentShape(Rectangle())
            .onTapGesture { if opens { toggle() } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(opens ? .isButton : [])
            if shown {
                VStack(alignment: .leading, spacing: 2) {
                    Text("$ \(t.arg)").foregroundStyle(P.secondary)
                    ForEach(Array(t.output.enumerated()), id: \.offset) { _, line in
                        Text(line).foregroundStyle(line.contains("FAIL") || line.contains("error") || line.contains("panicked") ? P.removed : Color.primary)
                    }
                }
                .font(P.monoSmall)
                .lineLimit(1)
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(P.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
    }
}

/// The agent's plan, pinned above the composer while it has steps left.
private struct PlanCard: View {
    let todos: [ChatItem.Todo]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Plan · \(todos.count { $0.state == .completed }) of \(todos.count)").font(P.foot.weight(.semibold)).foregroundStyle(P.secondary)
                .frame(height: 28)
            ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                HStack(spacing: 8) {
                    Group {
                        switch t.state {
                        case .completed: Image(systemName: "checkmark.circle").foregroundStyle(P.secondary)
                        case .inProgress: ProgressView().controlSize(.small)
                        case .pending: Image(systemName: "circle").foregroundStyle(P.secondary)
                        }
                    }
                    .frame(width: 20, height: 20)
                    Text(t.text).font(P.sub).foregroundStyle(t.state == .completed ? P.secondary : Color.primary).lineLimit(1)
                }
                .frame(height: 28)
                .accessibilityElement(children: .combine)
                .accessibilityValue(t.state == .completed ? "done" : t.state == .inProgress ? "in progress" : "to do")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
    }
}

/// An edit: the file, how much changed, and its lines out and in (fold it with its header).
private struct EditCard: View {
    let file: String
    let diff: [String]
    let added: UInt32
    let removed: UInt32
    let failed: Bool
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: "doc").foregroundStyle(P.secondary)
                    Text(file).font(P.monoSmall.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(removed > 0 ? "+\(added) −\(removed)" : "+\(added)").font(P.monoSmall).foregroundStyle(failed ? P.removed : P.added)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(P.secondary).rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .frame(height: P.target)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(diff.prefix(12).enumerated()), id: \.offset) { _, line in
                        let sign = line.first ?? " "
                        HStack(spacing: 0) {
                            Text(sign == "-" ? "−" : String(sign)).foregroundStyle(P.secondary).frame(width: 24)
                            Text(line.dropFirst()).foregroundStyle(sign == "+" ? P.added : sign == "-" ? P.removed : .primary).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 18)
                        .background(sign == "+" ? P.addedFill : sign == "-" ? P.removedFill : .clear)
                    }
                }
                .font(P.monoTiny)
                .transition(.opacity)
            }
            let shown = open ? min(diff.count, 12) : 0
            let total = Int(added + removed)
            if total > shown {
                Text(open ? "\(total - shown) more lines" : "\(total) lines").font(P.foot).foregroundStyle(P.secondary)
                    .padding(.horizontal, 12).frame(height: 36)
            }
        }
        .clipped()
        .card(P.radiusTile)
    }
}
