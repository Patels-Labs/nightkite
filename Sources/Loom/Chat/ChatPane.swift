import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// A chat session at full size: the conversation in one 680 pt column on the content surface, and a glass
/// composer floating at the bottom.
struct ChatPane: View {
    let session: Session
    let daemon: Daemon
    let folder: Folder?

    @State private var failure: String?
    @State private var openTools: Set<UInt32> = []
    @State private var scroll = ScrollPosition()
    /// Whether you're reading at the end, so growth should bring the end into view.
    @State private var following = true
    /// You're scrolling (not the layout), so where it stops says whether to keep following.
    @State private var scrolling = false
    /// It has been placed at the end once: later moves glide, the first doesn't.
    @State private var placed = false
    /// When this turn started: when you sent, or when it was found working.
    @State private var since: Date?
    @FocusState private var composing: Bool

    private var items: [ChatItem] { daemon.chats[session.id] ?? [] }
    /// Who you're talking to: Claude, or an ACP agent by its name.
    private var who: String { session.agent == .acp ? session.agentName : "Claude" }
    /// Sending is for between turns; the daemon refuses it otherwise.
    private var canSend: Bool { session.state == .idle || session.state == .ended }
    private var draft: String {
        get { Workspace.shared.drafts[session.id] ?? "" }
        nonmutating set { Workspace.shared.drafts[session.id] = newValue.isEmpty ? nil : newValue }
    }

    var body: some View {
        let blocks = Block.from(items)
        let firstAsk = blocks.first { if case .ask = $0.kind { true } else { false } }?.id
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s16) {  // not lazy: its height animates, so growth eases in (chats keep at most 400 items)
                // Only once it has loaded: an existing chat would flash this while its items arrive.
                if blocks.isEmpty && daemon.chats[session.id] != nil {
                    Text("\(who) is ready in \(folder?.name ?? "this folder"). What should it do?")
                        .loomText(.footnote)
                        .frame(maxWidth: .infinity)
                }
                ForEach(blocks) {
                    block(for: $0, last: $0.id == blocks.last?.id, primaryAsk: $0.id == firstAsk)
                        // New things rise into place; the conversation above makes room smoothly rather than jumping.
                        .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: Space.s8)), removal: .opacity))
                }
                // From the moment you send until it's done: it's thinking, and for how long. (A running step says
                // what it's doing itself.)
                if let since, !Self.stepRunning(blocks) {
                    Thinking(since: since).transition(.opacity)
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, Space.s24)
            .padding(.top, 96)
            .padding(.bottom, Space.s16)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        // The conversation fades out under the tabs and breadcrumb rather than running behind their words.
        .mask {
            VStack(spacing: 0) {
                Color.clear.frame(height: 76)
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 20)
                Color.black
            }
        }
        // Every change re-lays out under one spring, the scroll view's own placement included, so growth (a new
        // step, a streamed line) eases in instead of jumping.
        .animation(Motion.smooth.animation, value: items)
        // Starts at the end, and glides to keep up as the conversation grows (a snap reads as a jump), unless
        // you've scrolled up to read.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)  // a short chat sits down by the composer
        .scrollPosition($scroll)
        // Only your own scrolling stops it following: layout settling (the composer taking its room, a chat
        // loading) leaves it at the end.
        .onScrollPhaseChange { _, phase, ctx in
            if phase == .interacting || phase == .decelerating { scrolling = true }
            if phase == .idle, scrolling {
                scrolling = false
                following = ctx.geometry.contentOffset.y >= Self.end(ctx.geometry) - 48
            }
        }
        // An offset, not the bottom edge: a position held to the edge snaps there on every change.
        .onScrollGeometryChange(for: CGFloat.self, of: Self.end) { old, end in
            guard following, end != old else { return }
            if placed { withAnimation(Motion.smooth.animation) { scroll.scrollTo(y: end) } } else { scroll.scrollTo(y: end) }
            placed = !items.isEmpty
        }
        .onChange(of: session.state, initial: true) { _, now in
            if now == .working || now == .starting { since = since ?? .now } else { since = nil }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Space.s8) {
                if let plan = Block.plan(items, working: session.state == .working) { PlanCard(todos: plan).transition(.move(edge: .bottom).combined(with: .opacity)) }
                composer
            }
            .animation(Motion.smooth.animation, value: Block.plan(items, working: session.state == .working))
        }
        // Already loaded (back on its tab), nothing changes to place it: once the composer has its room, go to the end.
        .task(id: session.id) {
            try? await Task.sleep(for: .milliseconds(60))
            guard !scrolling else { return }
            following = true
            scroll.scrollTo(edge: .bottom)
        }
        .onAppear {
            daemon.follow(session.id)
            composing = true
        }
        .onDisappear { daemon.unfollow(session.id) }
    }

    /// Whether the last thing is a step still running (it shows what it's doing itself).
    static func stepRunning(_ blocks: [Block]) -> Bool {
        if case let .tools(t)? = blocks.last?.kind { t.last?.result == nil } else { false }
    }

    /// The offset that shows the end. (The container already leaves out the insets, the composer's among them.)
    private static func end(_ g: ScrollGeometry) -> CGFloat {
        max(-g.contentInsets.top, g.contentSize.height - g.containerSize.height - g.contentInsets.top)
    }

    // ponytail: every delta rebuilds the blocks and re-parses visible Markdown; cache per item if long chats lag.
    @ViewBuilder private func block(for b: Block, last: Bool, primaryAsk: Bool) -> some View {
        switch b.kind {
        case let .user(text, sent):
            YourMessage(text: text, sent: sent, canSend: canSend,
                        edit: { draft = draft.isEmpty ? text : draft + "\n" + text; composing = true },
                        again: { send(again: text) })
        case let .text(text):
            Text(Self.markdown(text))
                .loomText(.body)
                .lineSpacing(4)
                .contentTransition(.identity)  // streamed words appear as they come; only the room for them eases
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("\(who): \(text)")
        case let .tools(tools):
            ToolsFold(tools: tools, folder: folder?.path, open: openTools.contains(b.id), running: last && session.state == .working) {
                withAnimation(Motion.smooth.animation) {
                    if openTools.remove(b.id) == nil { openTools.insert(b.id) }
                }
            }
        case let .edit(arg, diff, added, removed, failed):
            EditCard(file: arg, folder: folder?.path, diff: diff, added: added, removed: removed, failed: failed)
        case let .ask(request, tool, title, arg):
            AskCard(title: title, why: "\(tool == "Bash" ? "A command" : tool) in \(folder?.name ?? "this folder")",
                    arg: tool == "Bash" ? "$ \(arg)" : arg, primary: primaryAsk) { allow in
                await answer(request, allow)
            }
        case let .meta(text):
            Text(text).loomText(.footnote).textSelection(.enabled)
        case let .signIn(agent, command):
            SignInCard(agent: agent, command: command) { signIn(command) }
        }
    }

    private var composer: some View {
        let text = Binding(get: { draft }, set: { draft = $0 })
        return VStack(alignment: .leading, spacing: Space.s8) {
            TextField(session.state == .ended ? "Message \(who) to pick up where it left off" : "Reply to \(who)", text: text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .focused($composing)
                .onSubmit { send() }
            HStack(spacing: Space.s8) {
                if let failure { Text(failure).loomText(.footnote).foregroundStyle(.red).lineLimit(1) }
                Spacer(minLength: 0)
                if !canSend {
                    Button { Task { await daemon.request(.chatInterrupt(session: session.id)) } } label: {
                        Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(SendButtonStyle())
                    .help(session.state == .needsYou ? "Stop instead of answering" : "Stop")
                    .accessibilityLabel("Stop")
                } else {
                    Button { send() } label: { Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)) }
                        .buttonStyle(SendButtonStyle())
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Send ↩")
                        .accessibilityLabel("Send")
                }
            }
            .frame(height: Height.h28)
        }
        .loomText(.body)
        .padding(EdgeInsets(top: Space.s12, leading: Space.s16, bottom: Space.s8, trailing: Space.s8))
        .glassSurface(radius: Radius.lgMax)
        .frame(maxWidth: 680)
        .padding(.horizontal, Space.s24)
        .padding(.bottom, Space.s16)
    }

    /// Signing in happens in a terminal: a shell in this folder, with the agent's sign-in command typed for you.
    private func signIn(_ command: String) {
        Task {
            guard case let .sessionChanged(shell) = await daemon.request(.newSession(folder: session.folder, agent: .shell, title: "Sign in", cols: 100, rows: 30)),
                  let t = shell.terminal else { failure = "Couldn’t open a terminal"; return }
            Workspace.shared.open(shell.id)
            daemon.input(Data((command + "\r").utf8), to: t)
        }
    }

    /// Sends what's in the reply box, or `again` (a message sent before) without touching the box.
    private func send(again: String? = nil) {
        let text = (again ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        if again == nil { draft = "" }
        failure = nil
        following = true  // you sent it: show it, and what comes back
        since = .now
        Task {
            if case let .error(message) = await daemon.request(.chatSend(session: session.id, text: text)) {
                failure = message
                since = nil
                if again == nil { draft = draft.isEmpty ? text : text + "\n" + draft }  // give it back, ahead of anything typed since
            }
        }
    }

    private func answer(_ request: String, _ allow: Bool) async {
        if case let .error(message) = await daemon.request(.chatAnswer(session: session.id, request: request, allow: allow)) {
            failure = message
        } else {
            failure = nil
        }
    }

    /// Inline Markdown (bold, italics, code, links), keeping the agent's line breaks.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// A run of tool calls under a line that says what they did and how long it took, and opens them. While the last
/// one runs, it shows under the line in words, with how long it's been going.
private struct ToolsFold: View {
    let tools: [ChatItem.Tool]
    let folder: String?
    let open: Bool
    let running: Bool
    let toggle: () -> Void
    @State private var shown: Set<Int> = []

    var body: some View {
        let title = [Block.summary(tools), Block.duration(tools)].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: Space.s4) {
            Button(action: toggle) {
                HStack(spacing: Space.s4) {
                    Text(title).lineLimit(1).contentTransition(.opacity)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .foregroundStyle(.secondary)
                .frame(height: Height.h24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.offset) { i, t in
                        Row(tool: t, folder: folder, shown: shown.contains(i)) {
                            withAnimation(Motion.smooth.animation) { if shown.remove(i) == nil { shown.insert(i) } }
                        }
                    }
                }
                .padding(.leading, Space.s12)
                .transition(.opacity)
            } else if running, let current = tools.last, current.result == nil {
                Live(tool: current)
                    .id(tools.count)  // a new step cross-fades in over the last
                    .transition(.opacity)
            }
        }
        .clipped()
    }

    /// The step running now: what it's doing, and for how long.
    struct Live: View {
        let tool: ChatItem.Tool
        var body: some View {
            HStack(spacing: Space.s8) {
                ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityHidden(true)
                Text(Block.doing(tool)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if tool.at > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(Block.took(ctx.date.timeIntervalSince1970 - Double(tool.at) / 1000)).monospacedDigit()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            }
            .frame(height: Height.h24)
            .accessibilityElement(children: .combine)
        }
    }

    /// A step as a sentence: what it did and what for, then how it went. A command opens to what it ran and the
    /// end of its output.
    struct Row: View {
        let tool: ChatItem.Tool
        let folder: String?
        let shown: Bool
        let toggle: () -> Void

        private var opens: Bool { tool.tool == "Bash" && !tool.arg.isEmpty }
        /// A path inside the folder, from the folder.
        private var inFolder: String {
            guard let folder, tool.arg.hasPrefix(folder + "/") else { return tool.arg }
            return String(tool.arg.dropFirst(folder.count + 1))
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.s8) {
                    Text(Block.toolName(tool.tool)).fontWeight(.semibold).frame(width: 44, alignment: .leading).lineLimit(1)
                    Group {
                        if tool.tool == "Bash", !tool.note.isEmpty { Text(tool.note) } else { Text(inFolder).font(.system(size: 12, design: .monospaced)) }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(tool.result ?? "").foregroundStyle(tool.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                    if opens {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(shown ? 90 : 0))
                    }
                }
                .font(.system(size: 12))
                .frame(height: Height.h24)
                .contentShape(Rectangle())
                .onTapGesture { if opens { toggle() } }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(opens ? .isButton : [])
                .accessibilityValue(opens ? (shown ? "expanded" : "collapsed") : "")
                if shown {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("$ \(tool.arg)").foregroundStyle(.secondary)
                        ForEach(Array(tool.output.enumerated()), id: \.offset) { _, line in
                            Text(line).foregroundStyle(Self.bad(line) ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                        }
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .padding(.horizontal, Space.s12)
                    .padding(.vertical, Space.s8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                    .padding(EdgeInsets(top: Space.s4, leading: 52, bottom: Space.s8, trailing: 0))
                    .transition(.opacity)
                }
            }
        }

        static func bad(_ line: String) -> Bool { line.contains("FAIL") || line.contains("error") || line.contains("panicked") }
    }
}

/// Between your message and its first step or words, and between steps: it's thinking, and for how long.
private struct Thinking: View {
    let since: Date

    var body: some View {
        HStack(spacing: Space.s8) {
            ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityHidden(true)
            Text("Thinking")
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(Block.took(ctx.date.timeIntervalSince(since))).monospacedDigit()
            }
            .foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(height: Height.h24)
        .accessibilityElement(children: .combine)
    }
}

/// The agent's plan, pinned above the composer while it has steps left: done, the one it's on now, what's next.
private struct PlanCard: View {
    let todos: [ChatItem.Todo]

    var body: some View {
        let done = todos.count { $0.state == .completed }
        VStack(alignment: .leading, spacing: 0) {
            Text("Plan · \(done) of \(todos.count)").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .frame(height: Height.h24)
            ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                HStack(spacing: Space.s8) {
                    Group {
                        switch t.state {
                        case .completed: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                        case .inProgress: ProgressView().controlSize(.small)
                        case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 16, height: 16)
                    Text(t.text).foregroundStyle(t.state == .completed ? .secondary : .primary).lineLimit(1)
                }
                .frame(height: Height.h24)
                .accessibilityElement(children: .combine)
                .accessibilityValue(t.state == .completed ? "done" : t.state == .inProgress ? "in progress" : "to do")
            }
        }
        .loomText(.body)
        .padding(.horizontal, Space.s16)
        .padding(.vertical, Space.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: Radius.lgMax)
        .frame(maxWidth: 680)
        .padding(.horizontal, Space.s24)
    }
}

/// An edit: the file, what changed in it, its lines out and in.
private struct EditCard: View {
    let file: String
    let folder: String?
    let diff: [String]
    let added: UInt32
    let removed: UInt32
    let failed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s8) {
                Image(systemName: "doc").foregroundStyle(.secondary)
                Text(shown).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Text("+\(added) −\(removed)").font(.system(size: 11, design: .monospaced)).foregroundStyle(failed ? Diff.removed : Diff.added)
                Spacer(minLength: 0)
                Button("Open in Editor") { Workspace.shared.openFile(at: file) }
                    .buttonStyle(QuietCapsuleButtonStyle.small)
                    .font(.system(size: 12))
            }
            .padding(.leading, Space.s12)
            .padding(.trailing, Space.s4)
            .frame(height: 34)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.enumerated()), id: \.offset) { _, line in
                    let sign = line.first ?? " "
                    HStack(spacing: 0) {
                        Text(sign == "-" ? "−" : String(sign)).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing).padding(.trailing, Space.s12)
                        Text(line.dropFirst()).foregroundStyle(sign == "+" ? Diff.added : sign == "-" ? Diff.removed : .primary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 20)
                    .background(sign == "+" ? Diff.addedFill : sign == "-" ? Diff.removedFill : .clear)
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.bottom, Space.s4)
        }
        .tileSurface()
    }

    /// The path inside the folder, else the whole path.
    private var shown: String {
        guard let folder, file.hasPrefix(folder + "/") else { return file }
        return String(file.dropFirst(folder.count + 1))
    }
}

/// Your message. Hovering it shows when you sent it, and Copy, Edit (back into the composer) and Send Again.
/// (Agents can't rewind a conversation, so there's no undo or branch.)
private struct YourMessage: View {
    let text: String
    let sent: UInt64
    let canSend: Bool
    let edit: () -> Void
    let again: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .trailing, spacing: Space.s4) {
            Text(text)
                .loomText(.body)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.horizontal, Space.s16)
                .padding(.vertical, Space.s8)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
            HStack(spacing: 2) {
                if let when = Block.when(sent) { Text(when).padding(.trailing, 6) }
                action("doc.on.doc", "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                action("pencil", "Edit", edit)
                action("arrow.clockwise", "Send Again", again).disabled(!canSend)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(height: Height.h24)
            .opacity(hovering ? 1 : 0)
            .animation(Motion.snap.animation, value: hovering)
        }
        .frame(maxWidth: 480, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("You\(Block.when(sent).map { ", \($0)" } ?? ""): \(text)")
        .accessibilityAction(named: "Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        .accessibilityAction(named: "Edit", edit)
        .accessibilityAction(named: "Send Again") { if canSend { again() } }
    }

    private func action(_ symbol: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).frame(width: Height.h24, height: Height.h24)
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.xs))
        .help(label == "Edit" ? "Edit: back into the reply box" : label)
        .accessibilityLabel(label)
    }
}

/// The agent needs you to sign in. Its own sign-in runs in a terminal; then you send your message again.
private struct SignInCard: View {
    let agent: String
    let command: String
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Sign in to \(agent)").fontWeight(.semibold)
                Text(command.isEmpty ? "Sign in from \(agent)’s own app, then send your message again."
                     : "It signs in with your account, in a terminal. When it’s done, send your message again.").loomText(.footnote)
            }
            if !command.isEmpty {
                Text(command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                HStack(spacing: Space.s8) {
                    Spacer(minLength: 0)
                    Button("Sign In in a Terminal", action: open).buttonStyle(ProminentButtonStyle())
                }
            }
        }
        .loomText(.body)
        .padding(EdgeInsets(top: Space.s12, leading: Space.s16, bottom: Space.s12, trailing: Space.s12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .tileSurface()
        .accessibilityElement(children: .contain)
    }
}

/// The agent asks before it acts. Deny or Allow; the answer goes back at once.
private struct AskCard: View {
    let title: String
    let why: String
    let arg: String
    /// The first open question takes ⌘↩.
    let primary: Bool
    let answer: (Bool) async -> Void
    @State private var answering = false

    private func reply(_ allow: Bool) {
        answering = true
        Task {
            await answer(allow)
            answering = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).fontWeight(.semibold)
                Text(why).loomText(.footnote)
            }
            if !arg.isEmpty {
                Text(arg).font(.system(size: 12, design: .monospaced)).lineSpacing(8).textSelection(.enabled).lineLimit(6)
            }
            HStack(spacing: Space.s8) {
                Spacer(minLength: 0)
                Button("Deny") { reply(false) }.buttonStyle(QuietCapsuleButtonStyle())
                Button("Allow") { reply(true) }.buttonStyle(ProminentButtonStyle())
                    .keyboardShortcut(primary ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
            .disabled(answering)
        }
        .loomText(.body)
        .padding(EdgeInsets(top: Space.s12, leading: Space.s16, bottom: Space.s12, trailing: Space.s12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .tileSurface()
    }
}

/// The ink circle that sends (or stops).
private struct SendButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .frame(width: Height.h28, height: Height.h28)
            .background(Ink.ink.color.opacity(enabled ? 1 : 0.4), in: Circle())
            .scaleEffect(configuration.isPressed ? Scale.press : 1)
            .animation(Motion.snap.animation, value: configuration.isPressed)
    }
}

/// Diff colours (the canvas's green and red, light and dark).
enum Diff {
    static let added = dynamic(light: (0x1A, 0x7F, 0x37, 1), dark: (0x56, 0xD3, 0x64, 1))
    static let removed = dynamic(light: (0xCF, 0x22, 0x2E, 1), dark: (0xFF, 0x7B, 0x72, 1))
    static let addedFill = dynamic(light: (0x1A, 0x7F, 0x37, 0.1), dark: (0x56, 0xD3, 0x64, 0.12))
    static let removedFill = dynamic(light: (0xCF, 0x22, 0x2E, 0.08), dark: (0xFF, 0x7B, 0x72, 0.12))

    private static func dynamic(light: (Int, Int, Int, Double), dark: (Int, Int, Int, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let c = a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? dark : light
            return NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: c.3)
        })
    }
}
