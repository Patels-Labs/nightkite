// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI
#if os(iOS)
import PhotosUI
#endif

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
    /// At the end, so it stays there as the chat grows. Scrolling up stops it; sending, or scrolling back, starts it.
    @State private var following = true
    /// When this turn started: when you sent, or when it was found working.
    @State private var since: Date?
    /// The message just copied, which says so for a moment.
    @State private var copied: UInt32?
    /// Images going with the next message.
    @State private var images: [ChatImage] = []
    /// Typed while the agent worked (with its images): sent when it's done.
    @State private var queued: (text: String, images: [ChatImage])?
    @State private var contextOpen = false
    @State private var modeOpen = false
    @State private var modelOpen = false
    #if os(iOS)
    @State private var picked: [PhotosPickerItem] = []
    #endif
    @FocusState private var composing: Bool

    public init(remote: Remote, session: Session) {
        self.remote = remote
        self.session = session
    }

    private var folder: Folder? { remote.folder(session.folder) }
    /// Sending is for between turns; the Mac refuses it otherwise.
    private var canSend: Bool { session.state == .idle || session.state == .ended }
    private var info: ChatInfo { remote.chatInfo[session.id] ?? ChatInfo() }
    private var who: String { remote.name(of: session) }

    public var body: some View {
        let items = remote.chats[session.id] ?? []
        let blocks = Block.from(items)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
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
        // A new block eases in; text streaming into one just grows (re-laying out the chat under a spring at every
        // word was what made it lag, and left the end under the reply box).
        .animation(P.smooth, value: blocks.count)
        // Starts at the end. While you're at the end the system keeps it there as the chat grows, the reply box
        // grows, or the keyboard comes and goes (and follows your finger as you pull it down): nothing here chases it.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
        .scrollPosition($scroll)
        // Only your own scrolling decides whether it follows: back at the end, it follows again.
        .onScrollPhaseChange { _, phase, ctx in
            if phase == .idle { following = Self.atEnd(ctx.geometry) }
        }
        .onChange(of: session.state, initial: true) { old, now in
            if now == .working || now == .starting { since = since ?? .now } else { since = nil }
            if now == .idle || now == .ended, let q = queued, canSend { queued = nil; send(q.text, q.images) }
        }
        .background(P.ground)
        // A bar, not just an inset: the chat fades out under it instead of showing round it.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            composer.animation(P.smooth, value: Block.plan(remote.chats[session.id] ?? [], working: session.state == .working))
        }
        .onAppear { remote.follow(session.id) }
        .onDisappear { remote.unfollow(session.id) }
    }

    /// Whether the end of the chat is in view (within 48 pt). By what's visible, so it holds however the reply box and
    /// the keyboard are counted in the insets.
    static func atEnd(_ g: ScrollGeometry) -> Bool {
        g.visibleRect.maxY >= g.contentSize.height - 48
    }

    @ViewBuilder private func block(_ b: Block, last: Bool) -> some View {
        switch b.kind {
        case let .user(text, sent, previews):
            // Press and hold: when you sent it, then Copy, Edit (back into the reply box) and Send Again.
            VStack(alignment: .trailing, spacing: 4) {
                if !previews.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(previews.enumerated()), id: \.offset) { _, b in
                            if let image = Self.image(b) { image.resizable().aspectRatio(contentMode: .fill).frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)) }
                        }
                    }
                }
                Text(text)
                    .font(P.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .card(P.radiusInner)
                    .contextMenu {
                        if let when = Block.when(sent) { Text(when) }
                        Button("Copy", systemImage: "doc.on.doc") { copy(text, b.id) }
                        Button("Edit", systemImage: "square.and.pencil") { draft = draft.isEmpty ? text : draft + "\n" + text; composing = true }
                        Button("Send Again", systemImage: "arrow.clockwise") { send(again: text) }.disabled(!canSend)
                    }
                if copied == b.id { Label("Copied", systemImage: "checkmark").font(P.foot).foregroundStyle(P.ink).transition(.opacity) }
            }
            .frame(maxWidth: 300, alignment: .trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel("You\(Block.when(sent).map { ", \($0)" } ?? ""): \(text)")
        case let .text(text):
            Words(text: text)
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
        case let .thinking(text, took):
            // Still going: the row under the chat says so, with its time.
            if !(last && took == 0 && session.state == .working) { PhoneThinking(text: text, took: took) }
        case let .error(text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(P.removed)
                Text(text).font(P.sub).frame(maxWidth: .infinity, alignment: .leading)
            }
        case let .answered(allowed, what):
            HStack(spacing: 6) {
                Image(systemName: allowed ? "checkmark" : "xmark").font(P.foot.weight(.semibold)).foregroundStyle(allowed ? P.added : P.removed)
                Text(allowed ? "Allowed" : "Denied").font(P.sub)
                Text("· \(what)").font(P.sub).foregroundStyle(P.secondary).lineLimit(1).truncationMode(.middle)
            }
        case let .footer(text, reply):
            HStack(spacing: 8) {
                Text(text).font(P.foot).foregroundStyle(P.secondary)
                Spacer(minLength: 0)
                if !reply.isEmpty {
                    Button { copy(reply, b.id) } label: {
                        Label(copied == b.id ? "Copied" : "Copy", systemImage: copied == b.id ? "checkmark" : "doc.on.doc")
                            .font(P.foot).foregroundStyle(copied == b.id ? P.ink : P.secondary).contentTransition(.symbolEffect(.replace))
                            .frame(minHeight: P.target).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, -10)
        case let .signIn(agent, command):
            // A slash command is the agent's own (Claude's /login): it runs in this chat's terminal, from here too.
            // Any other sign-in is a shell command, and shells only start on the Mac.
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in to \(agent)").font(P.headline)
                    Text(command.hasPrefix("/")
                         ? "This chat opens in its terminal and \(command) starts there. When you’re signed in, switch back to Chat and send your message again."
                         : "\(agent) needs you to sign in on your Mac. Then send your message again.")
                        .font(P.foot).foregroundStyle(P.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if command.hasPrefix("/") {
                    Button("Sign In in Terminal") { Task { failure = await remote.setView(session.id, chat: false) } }
                        .buttonStyle(Capsule44(prominent: true))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }

    /// Whether the last fold already shows what's running.
    private func runningShown(_ blocks: [Block]) -> Bool {
        guard case let .tools(t)? = blocks.last?.kind, let current = t.last else { return false }
        return current.result == nil
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The plan at the top of the same glass (glass under 12 pt apart is one glass).
            if let plan = Block.plan(remote.chats[session.id] ?? [], working: session.state == .working) {
                PlanList(todos: plan).padding(.horizontal, 12).padding(.top, 8).transition(.opacity)
            }
            // Typing / at the start lists the agent's commands; a tap fills one in.
            if draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) {
                let hits = Block.commands(info.commands, matching: String(draft.dropFirst())).prefix(5)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hits), id: \.name) { c in
                        Button { draft = "/\(c.name) " } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("/" + c.name).font(P.sub.weight(.semibold))
                                if !c.detail.isEmpty { Text(c.detail).font(P.foot).foregroundStyle(P.secondary).lineLimit(1) }
                            }
                            .frame(maxWidth: .infinity, minHeight: P.target, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .transition(.opacity)
            }
            if let queued = queued?.text {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Queued · sends when \(who) finishes").font(P.foot).foregroundStyle(P.secondary)
                        Text(queued).font(P.sub).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button { draft = draft.isEmpty ? queued : draft; images = self.queued?.images ?? []; self.queued = nil } label: { Image(systemName: "xmark").frame(width: P.target, height: P.target) }
                        .buttonStyle(.plain).foregroundStyle(P.secondary).accessibilityLabel("Take it back")
                }
                .padding(.leading, 12)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))  // the box's 26, less 8
            }
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(images.enumerated()), id: \.offset) { i, im in
                            if let image = Self.image(im.preview) {
                                image.resizable().aspectRatio(contentMode: .fill).frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(alignment: .topTrailing) {
                                        Button { withAnimation(P.quick) { _ = images.remove(at: i) } } label: {
                                            Image(systemName: "xmark.circle.fill").font(.system(size: 18)).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                                        }
                                        .buttonStyle(.plain).padding(2).accessibilityLabel("Remove image")
                                    }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            TextField(session.state == .ended ? "Message \(remote.name(of: session)) to pick up where it left off" : "Reply to \(remote.name(of: session))", text: $draft, axis: .vertical)
                .font(P.body)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($composing)
                .onSubmit { send() }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            HStack(spacing: 0) {
                if info.images {
                    let plus = Image(systemName: "plus").font(.system(size: 17, weight: .medium)).replyControl()
                    Group {
                        #if os(iOS)
                        PhotosPicker(selection: $picked, maxSelectionCount: 6, matching: .images) { plus }
                            .buttonStyle(.plain)
                            .onChange(of: picked) { _, items in Task { await take(items) } }
                        #else
                        plus  // the renders on the Mac show it in its place
                        #endif
                    }
                    .foregroundStyle(P.secondary)
                    .accessibilityLabel("Add photos")
                }
                if !info.modes.isEmpty {
                    Button { modeOpen = true } label: {
                        Image(systemName: ModeSheet.symbol(info.mode, info.modes.first { $0.id == info.mode }?.name ?? "")).font(.system(size: 16)).replyControl()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(P.secondary)
                    .sheet(isPresented: $modeOpen) {
                        ModeSheet(modes: info.modes, chosen: info.mode, pick: { m in Task { failure = await remote.set(session.id, mode: m) } }) { modeOpen = false }
                            .presentationDetents([.medium])
                    }
                    .accessibilityLabel("Permission mode: \(info.modes.first { $0.id == info.mode }?.name ?? "")")
                }
                if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed).lineLimit(2).padding(.leading, 4) }
                Spacer(minLength: 12)
                if !info.models.isEmpty {
                    Button { modelOpen = true } label: {
                        HStack(spacing: 4) {
                            Text(info.models.first { $0.id == info.model }?.name ?? "Default")
                            if let e = info.efforts.first(where: { $0.id == info.effort }) { Text(e.name).foregroundStyle(P.secondary) }
                        }
                        .font(P.foot)
                        .lineLimit(1)
                        .replyControl(width: nil)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary)
                    .layoutPriority(1)  // an error beside it wraps first
                    .padding(.trailing, info.context == nil ? 12 : 2)  // the ring's frame has 10 of its own round it
                    .sheet(isPresented: $modelOpen) {
                        ModelSheet(info: info, choose: { model, effort in
                            if let model { failure = await remote.set(session.id, model: model) }
                            if let effort { failure = await remote.set(session.id, effort: effort) }
                            return failure == nil
                        }) { modelOpen = false }
                            .presentationDetents([.medium, .large])
                    }
                }
                if let context = info.context {
                    Button { contextOpen = true } label: {
                        ZStack {
                            Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2)
                            Circle().trim(from: 0, to: max(0.02, context.fraction)).stroke(context.fraction >= 0.8 ? P.ink : P.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                        }
                        .frame(width: 16, height: 16).replyControl()
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 2)
                    .accessibilityLabel("Context, \(Int(context.fraction * 100))% used")
                    .popover(isPresented: $contextOpen) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Context · \(Block.tokens(context.used)) of \(Block.tokens(context.max))").font(P.headline)
                            ForEach(Array(context.parts.prefix(6).enumerated()), id: \.offset) { _, p in
                                HStack { Text(p.name).font(P.sub); Spacer(); Text(Block.tokens(p.tokens)).font(P.monoSmall).foregroundStyle(P.secondary) }
                            }
                            if info.commands.contains(where: { $0.name == "compact" }) && canSend {
                                Button("Compact Now") { contextOpen = false; send(again: "/compact") }.buttonStyle(Capsule44())
                            }
                        }
                        .padding(16)
                        .frame(minWidth: 280)
                        .presentationCompactAdaptation(.popover)
                    }
                }
                if canSend || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button { send() } label: {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            .replyControl()
                            .background(P.ink, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty ? 0.4 : 1)
                    .accessibilityLabel(canSend ? "Send" : "Queue")
                } else {
                    Button {
                        Task { failure = await remote.interrupt(session.id) }
                    } label: {
                        RoundedRectangle(cornerRadius: 3).fill(P.card).frame(width: 12, height: 12)
                            .replyControl()
                            .background(Color.primary, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop \(remote.name(of: session))")
                }
            }
        }
        .padding(8)
        // One 8 pt inset all round, so the corners are concentric with the send button's 18 pt. Words sit 20 pt in,
        // over the first glyph's edge.
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// Sends what's in the reply box, or `again` (a message sent before) without touching the box. While the agent
    /// works, what's typed is queued instead, and goes when it's done.
    private func send(again: String? = nil) {
        let text = (again ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let attached = again == nil ? images : []
        guard !text.isEmpty || !attached.isEmpty else { return }
        if !canSend {
            guard again == nil else { return }
            queued = queued.map { ($0.text.isEmpty ? text : text.isEmpty ? $0.text : $0.text + "\n\n" + text, $0.images + attached) } ?? (text, attached)
            draft = ""
            images = []
            return
        }
        if again == nil { draft = ""; images = [] }
        send(text, attached)
    }

    /// Sends words with images (a message of images alone asks what's in them).
    private func send(_ words: String, _ attached: [ChatImage]) {
        let text = words.isEmpty ? "What’s in this image?" : words
        guard attached.reduce(0, { $0 + $1.data.count + $1.preview.count }) <= 850_000 else {
            failure = "Those photos are too big to send together. Send fewer."
            images = attached
            return
        }
        failure = nil
        if !following { withAnimation(P.smooth) { scroll.scrollTo(edge: .bottom) } }
        following = true
        since = .now
        Task {
            if let m = await remote.send(text, to: session.id, images: attached) {
                failure = m
                since = nil
                if draft.isEmpty { draft = words; images = attached }  // give it back
            }
        }
    }

    private func copy(_ text: String, _ id: UInt32) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        #endif
        withAnimation(P.quick) { copied = id }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == id { withAnimation(P.quick) { copied = nil } }
        }
    }

    static func image(_ base64: String) -> Image? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        #if os(iOS)
        return UIImage(data: data).map(Image.init(uiImage:))
        #else
        return NSImage(data: data).map(Image.init(nsImage:))
        #endif
    }

    #if os(iOS)
    /// Photos picked, made small enough to send (2048 pt on a side), each with a preview.
    private func take(_ items: [PhotosPickerItem]) async {
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self), let ui = UIImage(data: data) else { continue }
            func jpeg(_ max: CGFloat, _ q: CGFloat) -> Data? {
                let k = min(1, max / Swift.max(ui.size.width, ui.size.height))
                let size = CGSize(width: (ui.size.width * k).rounded(), height: (ui.size.height * k).rounded())
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1  // pixels, not points: at the screen's 3x a photo would be several MB
                return UIGraphicsImageRenderer(size: size, format: format).image { _ in ui.draw(in: CGRect(origin: .zero, size: size)) }.jpegData(compressionQuality: q)
            }
            // A message is one 1 MB frame, so each photo stays under ~150 KB.
            let tries: [(CGFloat, CGFloat)] = [(1568, 0.8), (1568, 0.6), (1200, 0.6), (900, 0.55), (700, 0.5)]
            guard let full = tries.lazy.compactMap({ jpeg($0.0, $0.1) }).first(where: { $0.count <= 150_000 }), let small = jpeg(160, 0.7) else { continue }
            withAnimation(P.bouncy) { images.append(ChatImage(mediaType: "image/jpeg", data: full.base64EncodedString(), preview: small.base64EncodedString())) }
        }
        picked = []
    }
    #endif

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// The path inside the folder, else the whole path.
    static func inFolder(_ file: String, _ folder: String?) -> String {
        guard let folder, file.hasPrefix(folder + "/") else { return file }
        return String(file.dropFirst(folder.count + 1))
    }
}

private extension View {
    /// A control in the reply box: 36 pt tall (and wide, unless it's words), answering touches 44 pt tall.
    func replyControl(width: CGFloat? = 36) -> some View {
        frame(width: width, height: 36).contentShape(Rectangle().inset(by: -(P.target - 36) / 2))
    }
}

/// Claude's thinking, folded to one line that says how long; it opens to the thinking, in secondary text.
/// A reply's words. A view of its own, so replies that haven't changed aren't parsed again for each key or streamed word.
private struct Words: View {
    let text: String

    var body: some View {
        Text(ChatView.markdown(text))
            .font(P.body)
            .lineSpacing(3)
            .contentTransition(.identity)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PhoneThinking: View {
    let text: String
    let took: UInt32
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(P.smooth) { open.toggle() } } label: {
                HStack(spacing: 4) {
                    Text(took >= 1000 ? "Thought for \(Block.took(Double(took) / 1000))" : took > 0 ? "Thought for a moment" : "Thought")
                    if !text.isEmpty { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0)) }
                }
                .font(P.sub).foregroundStyle(P.secondary).frame(minHeight: P.target).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
            .disabled(text.isEmpty)
            if open {
                Text(text).font(P.sub).foregroundStyle(P.secondary).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: P.radiusInner, style: .continuous))
            }
        }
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
                .padding(.horizontal, 12)
                .card(P.radiusInner)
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
                Text(Block.toolName(t.tool)).font(P.sub.weight(.semibold)).frame(width: 52, alignment: .leading).lineLimit(1)
                Group {
                    if t.tool == "Bash", !t.note.isEmpty { Text(t.note).font(P.sub) } else { Text(ChatView.inFolder(t.arg, folder)).font(P.mono) }
                }
                .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(t.result ?? "").font(P.mono).foregroundStyle(t.failed ? P.removed : P.secondary).lineLimit(1)
                if opens {
                    Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(P.secondary).rotationEffect(.degrees(shown ? 90 : 0))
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(top: -4, leading: 60, bottom: 12, trailing: 0))
                .transition(.opacity)
            }
        }
    }
}

/// The agent's plan, at the top of the composer's glass while it has steps left.
private struct PlanList: View {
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
        .card(P.radiusInner)
    }
}
