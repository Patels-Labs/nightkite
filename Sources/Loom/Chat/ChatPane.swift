import AppKit
import LoomKit
import Shuttle
import SwiftUI
import UniformTypeIdentifiers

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
    /// How many blocks there were when you scrolled away from the end: the jump button counts what came since.
    @State private var seen = 0
    /// When this turn started: when you sent, or when it was found working.
    @State private var since: Date?
    /// Sends so far: the send button glints on each.
    @State private var sends = 0
    /// Going with the next message.
    @State private var attachments: [Attachment] = []

    /// The `/` or `@` list's highlighted row.
    @State private var pick = 0
    /// A list closed with esc stays closed until the draft changes.
    @State private var dismissed: String?
    @State private var modelOpen = false
    @State private var modeOpen = false
    /// Closes a popover a beat after a pick (so the check is seen); cancelled by a reopen or another pick.
    @State private var closing: Task<Void, Never>?
    @State private var contextOpen = false
    @State private var dropping = false
    @State private var pasteMonitor: Any?
    /// The window this chat is in: its key monitors act only on its own keys.
    @State private var host = HostWindow.Box()
    @FocusState private var composing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [ChatItem] { daemon.chats[session.id] ?? [] }
    private var info: ChatInfo { daemon.chatInfo[session.id] ?? ChatInfo() }
    /// Who you're talking to: Claude, or an ACP agent by its name.
    private var who: String { session.agent == .acp ? session.agentName : "Claude" }
    /// Sending is for between turns; the daemon refuses it otherwise.
    private var canSend: Bool { session.state == .idle || session.state == .ended }
    private var working: Bool { session.state == .working || session.state == .starting || session.state == .needsYou }
    private var draft: String {
        get { Workspace.shared.drafts[session.id] ?? "" }
        nonmutating set { Workspace.shared.drafts[session.id] = newValue.isEmpty ? nil : newValue }
    }
    private var trigger: Trigger? { draft == dismissed ? nil : Trigger.of(draft) }
    /// Typed while the agent worked: sent when it's done (or now, with Send Now).
    private var queued: (text: String, attachments: [Attachment])? {
        get { Workspace.shared.queued[session.id] }
        nonmutating set { Workspace.shared.queued[session.id] = newValue }
    }

    var body: some View {
        let blocks = Block.from(items)
        let firstAsk = blocks.first { if case .ask = $0.kind { true } else { false } }?.id
        let lastYours = blocks.last { if case .user = $0.kind { true } else { false } }?.id
        let lastFooter = blocks.last { if case .footer = $0.kind { true } else { false } }?.id
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s16) {  // not lazy: its height animates, so growth eases in (chats keep at most 400 items)
                // Only once it has loaded: an existing chat would flash this while its items arrive.
                if blocks.isEmpty && daemon.chats[session.id] != nil {
                    EmptyChat(who: who, folder: folder?.name ?? "this folder")
                }
                ForEach(blocks) {
                    block(for: $0, last: $0.id == blocks.last?.id, primaryAsk: $0.id == firstAsk, yours: $0.id == lastYours, latestFooter: $0.id == lastFooter)
                        // New things rise into place; the conversation above makes room smoothly rather than jumping.
                        .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Space.s8)), removal: .opacity))
                }
                // From the moment you send until it's done: it's thinking, and for how long. (A running step, or
                // thinking that streams, says what it's doing itself.)
                if let since, !Self.liveShown(blocks, working: session.state == .working) {
                    Thinking(since: since).transition(.opacity)
                }
            }
            // 16 pt inside the composer's edges, so the words line up with what you type.
            .frame(maxWidth: 680 - 2 * Space.s16)
            .padding(.horizontal, Space.s24 + Space.s16)
            .padding(.top, 96)
            .padding(.bottom, Space.s24 + Space.s8)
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
                let atEnd = ctx.geometry.contentOffset.y >= Self.end(ctx.geometry) - 48
                if following, !atEnd { seen = blocks.count }
                withAnimation(Motion.quick.animation) { following = atEnd }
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
            // Between turns (or after it stopped): what you queued goes now.
            if now == .idle || now == .ended { drainQueue() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Space.s8) {
                if !following && !blocks.isEmpty {
                    JumpToLatest(new: max(0, blocks.count - seen)) {
                        following = true
                        withAnimation(Motion.smooth.animation) { scroll.scrollTo(edge: .bottom) }
                    }
                    .transition(.scale(scale: Scale.appear).combined(with: .opacity))
                }
                composer
            }
            .animation(Motion.bouncy.animation, value: following)
            .animation(Motion.smooth.animation, value: Block.plan(items, working: session.state == .working))
        }
        .overlay(alignment: .bottom) { menu }
        .background(HostWindow(box: host))
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
            take(providers)
            return true
        }
        // `--snapshot-popover`: the chosen popover, open.
        .task {
            guard let p = Snapshot.popover else { return }
            try? await Task.sleep(for: .seconds(2.5))
            switch p { case "model": modelOpen = true; case "mode": modeOpen = true; default: contextOpen = true }
        }
        // Already loaded (back on its tab), nothing changes to place it: once the composer has its room, go to the end.
        .task(id: session.id) {
            drainQueue()  // queued while you were on another tab, and the agent has since finished
            try? await Task.sleep(for: .milliseconds(60))
            guard !scrolling else { return }
            following = true
            scroll.scrollTo(edge: .bottom)
        }
        .onAppear {
            daemon.follow(session.id)
            daemon.watch(session.folder)
            composing = true
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in pasted(e) || shiftTab(e) ? nil : e }
        }
        .onDisappear {
            daemon.unfollow(session.id)
            daemon.unwatch(session.folder)
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        }
    }

    /// Whether the conversation already shows what's live (a running step, or thinking streaming in).
    static func liveShown(_ blocks: [Block], working: Bool) -> Bool {
        switch blocks.last?.kind {
        case let .tools(t)?: t.last?.result == nil
        case let .thinking(_, took)?: working && took == 0
        default: false
        }
    }

    /// The offset that shows the end. (The container already leaves out the insets, the composer's among them.)
    private static func end(_ g: ScrollGeometry) -> CGFloat {
        max(-g.contentInsets.top, g.contentSize.height - g.containerSize.height - g.contentInsets.top)
    }

    // ponytail: every delta rebuilds the blocks and re-parses visible Markdown; cache per item if long chats lag.
    @ViewBuilder private func block(for b: Block, last: Bool, primaryAsk: Bool, yours: Bool, latestFooter: Bool) -> some View {
        switch b.kind {
        case let .user(text, sent, images):
            YourMessage(text: text, sent: sent, images: images, canSend: canSend, who: who, last: yours,
                        edit: { draft = draft.isEmpty ? text : text + "\n" + draft; composing = true },
                        again: { send(text, []) })
        case let .text(text):
            MarkdownView(text: text, breaks: true, code: { code, lang in AnyView(CodeTile(code: code, language: lang)) })
                .loomText(.body)
                .contentTransition(.identity)  // streamed words appear as they come; only the room for them eases
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(who): \(text)")
        case let .thinking(text, took):
            ThinkingBlock(text: text, took: took, live: last && took == 0 && session.state == .working)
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
            .transition(.scale(scale: Scale.appear).combined(with: .opacity))
        case let .answered(allowed, what):
            AnsweredRow(allowed: allowed, what: what)
        case let .footer(text, reply):
            TurnFooter(text: text, reply: reply, latest: latestFooter)
        case let .meta(text):
            Text(text).loomText(.footnote).textSelection(.enabled)
        case let .error(text):
            ErrorRow(text: text, retry: lastSent.map { t in { send(t, []) } })
        case let .signIn(agent, command):
            SignInCard(agent: agent, command: command) { signIn(command) }
        }
    }

    /// Your last message, for Try Again.
    private var lastSent: String? {
        for it in items.reversed() { if case let .user(t) = it.kind { return t } }
        return nil
    }

    // MARK: Composer

    private var composer: some View {
        let text = Binding(get: { draft }, set: { new in
            // A long paste folds into a chip.
            let added = new.count - draft.count
            if added > 0, new.hasPrefix(draft), Attachment.isLong(String(new.dropFirst(draft.count))) {
                withAnimation(Motion.bouncy.animation) { attachments.append(Attachment(kind: .paste(String(new.dropFirst(draft.count))))) }
                draft = draft  // the field shows the box as it was, the paste being in its chip
                return
            }
            draft = new
            pick = 0
        })
        let plan = Block.plan(items, working: session.state == .working)
        return VStack(alignment: .leading, spacing: Space.s8) {
            if let plan { PlanList(todos: plan).padding(.bottom, Space.s4).transition(.opacity) }
            if let q = queued {
                HStack(spacing: Space.s8) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Queued · sends when \(who) finishes").loomText(.footnote)
                        Text(q.text).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Button("Send Now") { sendNow() }.buttonStyle(QuietCapsuleButtonStyle.small).font(.system(size: 12))
                    ActionButton(symbol: "xmark", help: "Take it back") {
                        withAnimation(Motion.quick.animation) { draft = draft.isEmpty ? q.text : draft; attachments = q.attachments; queued = nil }
                    }
                }
                .padding(EdgeInsets(top: 6, leading: Space.s12, bottom: 6, trailing: 6))
                .cardSurface()
                .transition(.scale(scale: Scale.appear, anchor: .bottom).combined(with: .opacity))
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.s8) {
                        ForEach(attachments) { a in
                            AttachmentChip(attachment: a, folder: folder?.path) { withAnimation(Motion.quick.animation) { attachments.removeAll { $0.id == a.id } } }
                        }
                    }
                    .padding(.top, 2).padding(.trailing, Space.s8)  // room for the image ×, which sits outside its corner
                }
                .animation(Motion.smooth.animation, value: attachments)
            }
            TextField(placeholder, text: text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .focused($composing)
                .onSubmit { submit() }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(keys: [.tab], phases: .down) { press in press.modifiers.contains(.shift) ? .ignored : complete() }
                .onKeyPress(.escape) { escape() }
                .padding(.trailing, Space.s8)
            HStack(spacing: Space.s4) {
                Button(action: chooseFiles) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).frame(width: Height.h28, height: Height.h28)
                }
                .buttonStyle(HoverButtonStyle(radius: Radius.lgMax))
                .padding(.leading, -Space.s8)
                .help("Attach files and images  ⌘⇧A")
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .accessibilityLabel("Attach")
                if !info.modes.isEmpty { modeMenu }
                if let failure { Text(failure).font(LoomFont.footnote.font).foregroundStyle(.red).lineLimit(1) }
                Spacer(minLength: 0)
                if !info.models.isEmpty || !info.efforts.isEmpty {
                    MenuChip(help: "Model and effort", accessibility: "Model, \(modelName)\(info.efforts.first { $0.id == info.effort }.map { ", effort \($0.name)" } ?? "")",
                             open: modelOpen, action: { closing?.cancel(); modelOpen.toggle() }) {
                        HStack(spacing: Space.s4) {
                            Text(modelName).contentTransition(.opacity)
                            if let e = info.efforts.first(where: { $0.id == info.effort }) { Text(e.name).foregroundStyle(.secondary).contentTransition(.opacity) }
                        }
                    }
                    // Anchored at the chevron, which stays put: the chip grows leftwards as its words change.
                    .overlay(alignment: .trailing) { Color.clear.frame(width: 22, height: Height.h28).allowsHitTesting(false)
                    .popover(isPresented: $modelOpen, arrowEdge: .top) {
                        ModelPopover(info: info, fast: session.agent == .claude, choose: { m, e in
                            set(model: m, effort: e)
                            if m != nil { closeSoon { modelOpen = false } }
                        }, openTerminal: {
                            modelOpen = false
                            Task { if case let .error(m) = await daemon.request(.setView(session: session.id, chat: false)) { failure = m } }
                        })
                    } }
                    .animation(Motion.glide.animation, value: modelName)
                    .animation(Motion.glide.animation, value: info.effort)
                }
                if let context = info.context {
                    Button { contextOpen.toggle() } label: { ContextRing(fraction: context.fraction).frame(width: Height.h28, height: Height.h28).contentShape(Circle()) }
                        .buttonStyle(HoverButtonStyle(radius: Radius.lgMax))
                        .help("\(Int((context.fraction * 100).rounded()))% of context used")
                        .accessibilityLabel("Context, \(Int((context.fraction * 100).rounded()))% used")
                        .popover(isPresented: $contextOpen, arrowEdge: .top) {
                            ContextPopover(context: context, compact: info.commands.contains { $0.name == "compact" } && canSend ? {
                                contextOpen = false
                                send("/compact", [])
                            } : nil)
                        }
                }
                ZStack {  // one place for Send and Stop, so the glint outlives the swap to Stop
                    if working && trimmed.isEmpty && attachments.isEmpty {
                        Button { Task { await daemon.request(.chatInterrupt(session: session.id)) } } label: {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(.white).frame(width: 10, height: 10)
                        }
                        .buttonStyle(SendButtonStyle())
                        .keyboardShortcut(".", modifiers: .command)
                        .help(session.state == .needsYou ? "Stop instead of answering  ⌘." : "Stop  ⌘.")
                        .accessibilityLabel("Stop")
                        .transition(.opacity)
                    } else {
                        Button { submit() } label: { Image(systemName: "arrow.up").font(.system(size: 13, weight: .semibold)) }
                            .buttonStyle(SendButtonStyle())
                            .disabled(trimmed.isEmpty && attachments.isEmpty)
                            .help(working ? "Queue  ↩" : "Send  ↩")
                            .accessibilityLabel(working ? "Queue" : "Send")
                            .transition(.opacity)
                    }
                }
                .glint(trigger: sends, in: Circle())  // it committed: the one light of §2
                .animation(Motion.quick.animation, value: working && trimmed.isEmpty && attachments.isEmpty)
            }
            .frame(height: Height.h28)
        }
        .loomText(.body)
        .padding(EdgeInsets(top: Space.s12, leading: Space.s16, bottom: Space.s8, trailing: Space.s8))
        .background(dropping ? Ink.ink.color.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: Radius.lgMax, style: .continuous))
        .glassSurface(radius: Radius.lgMax)
        .animation(Motion.snap.animation, value: dropping)
        .animation(Motion.smooth.animation, value: queued?.text)
        .frame(maxWidth: 680)
        .padding(.horizontal, Space.s24)
        .padding(.bottom, Space.s16)
    }

    private var placeholder: String {
        if dropping { return "Drop to attach" }
        if working { return "\(who) is working · ↩ queues your message" }
        return session.state == .ended ? "Message \(who) to pick up where it left off" : "Reply to \(who)"
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var modelName: String { info.models.first { $0.id == info.model }?.name ?? (info.model.isEmpty ? "Default" : info.model) }

    private var modeMenu: some View {
        MenuChip(help: "Permission mode  ⇧⇥", accessibility: "Permission mode, \(info.modes.first { $0.id == info.mode }?.name ?? "")",
                 open: modeOpen, action: { closing?.cancel(); modeOpen.toggle() }) {
            HStack(spacing: 6) {
                Image(systemName: Self.modeSymbol(info.mode)).font(.system(size: 13)).foregroundStyle(.secondary).contentTransition(.symbolEffect(.replace))
                Text(info.modes.first { $0.id == info.mode }?.name ?? "Mode").contentTransition(.opacity)
            }
        }
        // Anchored at its glyph, which stays put: the chip grows rightwards as its words change.
        .overlay(alignment: .leading) { Color.clear.frame(width: 30, height: Height.h28).allowsHitTesting(false)
        .popover(isPresented: $modeOpen, arrowEdge: .top) {
            ModePopover(modes: info.modes, chosen: info.mode) { m in
                set(mode: m)
                closeSoon { modeOpen = false }
            }
        } }
        .animation(Motion.quick.animation, value: info.mode)
    }

    private func closeSoon(_ close: @escaping @MainActor () -> Void) {
        closing?.cancel()
        closing = Task {
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { close() }
        }
    }

    static func modeSymbol(_ id: String) -> String {
        switch id.lowercased() {
        case "acceptedits", "accept-edits": "pencil"
        case "plan": "list.bullet"
        case "auto", "bypasspermissions": "shield"
        default: "hand.raised"
        }
    }

    // MARK: The / and @ lists

    @ViewBuilder private var menu: some View {
        if let trigger, composing {
            let rows = rows(for: trigger)
            PickList(title: title(for: trigger), rows: rows, selected: $pick,
                     hints: trigger.isCommand ? ["↑↓ choose", "⇥ complete", "↩ run", "esc close"] : ["↑↓ choose", "↩ add", "Drop files here too"]) { r in choose(r) }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, Space.s24 + Space.s8)
                .padding(.bottom, composerHeight + Space.s16 + Space.s8)
                .frame(maxWidth: .infinity)
                .transition(.scale(scale: Scale.appear, anchor: .bottomLeading).combined(with: .opacity))
                .animation(Motion.bouncy.animation, value: trigger.isCommand)
        }
    }

    /// Roughly how tall the composer is now, to sit the lists above it.
    private var composerHeight: CGFloat {
        var h: CGFloat = 76 + CGFloat(max(0, draft.split(separator: "\n", omittingEmptySubsequences: false).count - 1)) * 17
        if !attachments.isEmpty { h += 58 }
        if queued != nil { h += 52 }
        if let p = Block.plan(items, working: session.state == .working) { h += 28 + CGFloat(p.count) * 24 }
        return h
    }

    private func title(for t: Trigger) -> String {
        switch t {
        case .command: "Commands and skills"
        case .mention: "Files in \(folder?.name ?? "this folder")"
        }
    }

    private func rows(for t: Trigger) -> [PickList.Row] {
        switch t {
        case let .command(q):
            return Block.commands(info.commands, matching: q).prefix(60).map {
                PickList.Row(id: $0.name, symbol: nil, mark: "/", title: $0.name, match: q, detail: $0.detail, trailing: $0.hint)
            }
        case let .mention(q):
            let entries = daemon.files[session.folder]?.tree.entries ?? []
            let ql = q.lowercased()
            let hits = entries.filter { ql.isEmpty || $0.path.lowercased().contains(ql) }
                .sorted { a, b in
                    let an = (a.path as NSString).lastPathComponent.lowercased().hasPrefix(ql), bn = (b.path as NSString).lastPathComponent.lowercased().hasPrefix(ql)
                    return an != bn ? an : a.path.count < b.path.count
                }
            return hits.prefix(40).map { e in
                let name = (e.path as NSString).lastPathComponent, dir = (e.path as NSString).deletingLastPathComponent
                return PickList.Row(id: e.path, symbol: e.dir ? "folder" : "doc", mark: nil, title: name + (e.dir ? "/" : ""), match: q,
                                    detail: dir.isEmpty ? "" : dir + "/", trailing: e.status ?? "")
            }
        }
    }

    private func choose(_ r: PickList.Row) {
        guard let t = trigger else { return }
        switch t {
        case .command: draft = "/\(r.id) "
        case let .mention(q): draft = String(draft.dropLast(q.count + 1)) + "@\(r.id) "
        }
        pick = 0
    }

    private func move(_ by: Int) -> KeyPress.Result {
        guard let t = trigger else {
            // ↑ in an empty box: your last message back, to edit.
            if by < 0, draft.isEmpty, let last = lastSent { draft = last; return .handled }
            return .ignored
        }
        let n = rows(for: t).count
        guard n > 0 else { return .handled }
        withAnimation(Motion.follow.animation) { pick = (pick + by + n) % n }
        return .handled
    }

    private func complete() -> KeyPress.Result {
        guard let t = trigger, let r = rows(for: t)[safe: pick] else { return .ignored }
        choose(r)
        return .handled
    }

    private func escape() -> KeyPress.Result {
        guard trigger != nil else { return .ignored }
        dismissed = draft
        return .handled
    }

    private func cycleMode() -> KeyPress.Result {
        guard !info.modes.isEmpty else { return .ignored }
        let i = info.modes.firstIndex { $0.id == info.mode } ?? -1
        set(mode: info.modes[(i + 1) % info.modes.count].id)
        return .handled
    }

    // MARK: Sending

    /// ↩: picks from an open list, else sends (or queues, while the agent works).
    private func submit() {
        if let t = trigger, let r = rows(for: t)[safe: pick] {
            if case .command = t, !r.title.isEmpty {
                // A command runs at once unless it takes something.
                if info.commands.first(where: { $0.name == r.id })?.hint.isEmpty ?? true {
                    draft = ""
                    if working { queued = queued.map { ($0.text + "\n\n/\(r.id)", $0.attachments) } ?? ("/\(r.id)", []) } else { send("/\(r.id)", []) }
                    return
                }
            }
            choose(r)
            return
        }
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        let (t, a) = (trimmed, attachments)
        draft = ""
        withAnimation(Motion.quick.animation) { attachments = [] }
        if working {
            withAnimation(Motion.smooth.animation) { queued = queued.map { ($0.text + "\n\n" + t, $0.attachments + a) } ?? (t, a) }
            return
        }
        send(t, a)
    }

    /// What you queued, sent now that the agent can take it.
    private func drainQueue() {
        guard let q = queued, canSend else { return }
        queued = nil
        send(q.text, q.attachments)
    }

    /// Stops the turn; what's queued goes as soon as it has.
    private func sendNow() {
        Task { await daemon.request(.chatInterrupt(session: session.id)) }
    }

    /// Sends words with attachments: files as @mentions, long pastes in a fence, images alongside.
    private func send(_ text: String, _ attached: [Attachment]) {
        var words = text
        var images: [ChatImage] = []
        for a in attached {
            switch a.kind {
            case let .image(i, _): images.append(i)
            case let .file(path): words += (words.isEmpty ? "" : " ") + "@" + AttachmentChip.relative(path, folder?.path).replacingOccurrences(of: " ", with: "\\ ")
            case let .paste(p): words += "\n\n```\n\(p)\n```"
            }
        }
        if !images.isEmpty, !info.images, !info.models.isEmpty { failure = "\(who) doesn’t take images"; return }
        if Attachment.size(attached) > 850_000 { failure = "Those images are too big to send together. Send fewer."; attachments = attached; draft = text; return }
        if words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { words = "What’s in this image?" }
        failure = nil
        following = true  // you sent it: show it, and what comes back
        since = .now
        sends += 1
        Task {
            if case let .error(message) = await daemon.request(.chatSend(session: session.id, text: words, images: images)) {
                failure = message
                since = nil
                if draft.isEmpty { draft = text; attachments = attached }  // give it back
            }
        }
    }

    private func set(model: String? = nil, effort: String? = nil, mode: String? = nil) {
        Task {
            if case let .error(m) = await daemon.request(.chatSet(session: session.id, model: model, effort: effort, mode: mode)) { failure = m }
        }
    }

    // MARK: Attaching

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if let path = folder?.path { panel.directoryURL = URL(filePath: path) }
        guard panel.runModal() == .OK else { return }
        withAnimation(Motion.bouncy.animation) { attachments += panel.urls.compactMap(Attachment.from) }
    }

    private func take(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, let a = Attachment.from(url) else { return }
                    Task { @MainActor in withAnimation(Motion.bouncy.animation) { attachments.append(a) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                _ = p.loadObject(ofClass: NSImage.self) { image, _ in
                    guard let image = image as? NSImage, let a = Attachment.from(image) else { return }
                    Task { @MainActor in withAnimation(Motion.bouncy.animation) { attachments.append(a) } }
                }
            }
        }
    }

    /// ⇧⇥ while typing: the next permission mode. (The window takes Shift-Tab for focus before the field sees it.)
    private func shiftTab(_ e: NSEvent) -> Bool {
        guard composing, let w = e.window, w === host.window, w.isKeyWindow, e.keyCode == 48,
              e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .shift, !info.modes.isEmpty else { return false }
        return cycleMode() == .handled
    }

    /// ⌘V with an image (and no text) on the clipboard, while typing: it attaches.
    private func pasted(_ e: NSEvent) -> Bool {
        guard composing, let w = e.window, w === host.window, w.isKeyWindow, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, e.charactersIgnoringModifiers == "v" else { return false }
        let pb = NSPasteboard.general
        guard pb.string(forType: .string) == nil else { return false }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            withAnimation(Motion.bouncy.animation) { attachments += urls.compactMap(Attachment.from) }
            return true
        }
        guard let image = NSImage(pasteboard: pb), let a = Attachment.from(image) else { return false }
        withAnimation(Motion.bouncy.animation) { attachments.append(a) }
        return true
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

private extension Trigger {
    var isCommand: Bool { if case .command = self { true } else { false } }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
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
                    Image(systemName: "chevron.right").font(.system(size: 13)).rotationEffect(.degrees(open ? 90 : 0))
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
                .padding(.horizontal, Space.s12)
                .cardSurface()  // the steps share one card: no fill per row, no lines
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
                    Image(systemName: Block.glyph(tool.tool)).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 14)
                    Text(Block.toolName(tool.tool)).fontWeight(.semibold).frame(width: 52, alignment: .leading).lineLimit(1)
                    Group {
                        if tool.tool == "Bash", !tool.note.isEmpty { Text(tool.note) } else { Text(inFolder).font(.system(size: 12, design: .monospaced)) }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(tool.result ?? "").foregroundStyle(tool.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                    if opens {
                        Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(shown ? 90 : 0))
                    }
                }
                .frame(height: 34)  // a one-line row (§5)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: -Space.s4, leading: 82, bottom: Space.s12, trailing: 0))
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
        .foregroundStyle(.secondary)
        .frame(height: Height.h24)
        .accessibilityElement(children: .combine)
    }
}

/// The agent's plan, at the top of the composer's glass while it has steps left: done, the one it's on now, what's next.
private struct PlanList: View {
    let todos: [ChatItem.Todo]

    var body: some View {
        let done = todos.count { $0.state == .completed }
        VStack(alignment: .leading, spacing: 0) {
            Text("Plan · \(done) of \(todos.count)").loomText(.headline)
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
        .frame(maxWidth: .infinity, alignment: .leading)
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

/// Your message, with previews of its images. Hovering it shows when you sent it, and Copy, Edit (back into the
/// reply box) and Send Again, 20 ms apart; your latest keeps them shown. Copy answers with a check and "Copied".
/// (Agents can't rewind a conversation, so there's no undo or branch.)
private struct YourMessage: View {
    let text: String
    let sent: UInt64
    let images: [String]
    let canSend: Bool
    let who: String
    let last: Bool
    let edit: () -> Void
    let again: () -> Void
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        let shown = hovering || last || copied
        VStack(alignment: .trailing, spacing: Space.s4) {
            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(images.enumerated()), id: \.offset) { _, b in
                        if let image = Preview.image(b) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                        }
                    }
                }
            }
            Text(text)
                .loomText(.body)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.horizontal, Space.s12)
                .padding(.vertical, Space.s8)
                .cardSurface()
            HStack(spacing: 2) {
                Group {
                    if copied {
                        Text("Copied").foregroundStyle(Ink.ink.color)
                    } else if let when = Block.when(sent) {
                        Text(when).foregroundStyle(.secondary)
                    }
                }
                .font(LoomFont.footnote.font)
                .padding(.trailing, 6)
                .transition(.opacity)
                .opacity(shown ? 1 : 0)
                CopyButton(text: { text }, copied: $copied).opacity(shown ? 1 : 0).animation(Motion.snap.animation.delay(shown ? 0.02 : 0), value: shown)
                ActionButton(symbol: "square.and.pencil", help: "Edit in the reply box", action: edit)
                    .opacity(shown ? 1 : 0).animation(Motion.snap.animation.delay(shown ? 0.04 : 0), value: shown)
                ActionButton(symbol: "arrow.clockwise", help: canSend ? "Send again" : "Waits until \(who) finishes", enabled: canSend, action: again)
                    .opacity(shown ? 1 : 0).animation(Motion.snap.animation.delay(shown ? 0.06 : 0), value: shown)
            }
            .frame(height: Height.h24)
            .animation(Motion.snap.animation, value: shown)
            .animation(Motion.quick.animation, value: copied)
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
        .padding(Space.s12)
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
        .padding(Space.s12)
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

/// Finds the window a view is in (kept in a box, so reading it doesn't redraw anything).
struct HostWindow: NSViewRepresentable {
    final class Box { weak var window: NSWindow? }
    let box: Box
    func makeNSView(context: Context) -> NSView { Probe(box: box) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Probe: NSView {
        let box: Box
        init(box: Box) { self.box = box; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); box.window = window }
    }
}
