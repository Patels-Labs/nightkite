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
    @FocusState private var composing: Bool

    private var items: [ChatItem] { daemon.chats[session.id] ?? [] }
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
            LazyVStack(alignment: .leading, spacing: Space.s16) {
                // Only once it has loaded: an existing chat would flash this while its items arrive.
                if blocks.isEmpty && daemon.chats[session.id] != nil {
                    Text("Claude is ready in \(folder?.name ?? "this folder"). What should it do?")
                        .loomText(.footnote)
                        .frame(maxWidth: .infinity)
                }
                ForEach(blocks) { block(for: $0, last: $0.id == blocks.last?.id, primaryAsk: $0.id == firstAsk) }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, Space.s24)
            .padding(.top, 96)
            .padding(.bottom, Space.s16)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        // Starts at the end, and stays there as the conversation grows, unless you've scrolled up to read.
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .onAppear {
            daemon.follow(session.id)
            composing = true
        }
        .onDisappear { daemon.unfollow(session.id) }
    }

    // ponytail: every delta rebuilds the blocks and re-parses visible Markdown; cache per item if long chats lag.
    @ViewBuilder private func block(for b: Block, last: Bool, primaryAsk: Bool) -> some View {
        switch b.kind {
        case let .user(text):
            Text(text)
                .loomText(.body)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.horizontal, Space.s16)
                .padding(.vertical, Space.s8)
                .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
                .frame(maxWidth: 480, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("You: \(text)")
        case let .text(text):
            Text(Self.markdown(text))
                .loomText(.body)
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Claude: \(text)")
        case let .tools(tools):
            ToolsFold(tools: tools, open: openTools.contains(b.id), running: last && session.state == .working) {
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
        }
    }

    private var composer: some View {
        let text = Binding(get: { draft }, set: { draft = $0 })
        return VStack(alignment: .leading, spacing: Space.s8) {
            TextField(session.state == .ended ? "Message Claude to pick up where it left off" : "Reply to Claude", text: text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .focused($composing)
                .onSubmit(send)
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
                    Button(action: send) { Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)) }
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

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        draft = ""
        failure = nil
        Task {
            if case let .error(message) = await daemon.request(.chatSend(session: session.id, text: text)) {
                failure = message
                draft = draft.isEmpty ? text : text + "\n" + draft  // give it back, ahead of anything typed since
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
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// What the column shows: items, with a run of tool calls folded into one.
struct Block: Identifiable, Equatable {
    let id: UInt32  // the first item's
    let kind: Kind

    enum Kind: Equatable {
        case user(String), text(String), meta(String)
        case tools([ChatItem])
        case edit(arg: String, diff: [String], added: UInt32, removed: UInt32, failed: Bool)
        case ask(request: String, tool: String, title: String, arg: String)
    }

    static func from(_ items: [ChatItem]) -> [Block] {
        var out: [Block] = []
        for it in items {
            switch it.kind {
            case let .user(t): out.append(Block(id: it.id, kind: .user(t)))
            case let .text(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .text(t))) }
            case let .meta(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .meta(t))) }
            case let .tool(_, arg, _, failed, diff, added, removed) where !diff.isEmpty:
                out.append(Block(id: it.id, kind: .edit(arg: arg, diff: diff, added: added, removed: removed, failed: failed)))
            case .tool:
                if case let .tools(run) = out.last?.kind, let first = out.last?.id {
                    out[out.count - 1] = Block(id: first, kind: .tools(run + [it]))
                } else {
                    out.append(Block(id: it.id, kind: .tools([it])))
                }
            case let .ask(request, tool, title, arg, allowed):
                switch allowed {
                case nil: out.append(Block(id: it.id, kind: .ask(request: request, tool: tool, title: title, arg: arg)))
                case false?: out.append(Block(id: it.id, kind: .meta("Denied: \(arg.isEmpty ? tool : arg)")))
                case true?: break  // the tool's own row says what happened
                }
            }
        }
        return out
    }
}

/// A run of tool calls under one line that opens it. The one running now shows under it with a spinner.
private struct ToolsFold: View {
    let tools: [ChatItem]
    let open: Bool
    let running: Bool
    let toggle: () -> Void

    var body: some View {
        let current = running ? tools.last.flatMap(Row.init) : nil
        VStack(alignment: .leading, spacing: Space.s4) {
            Button(action: toggle) {
                HStack(spacing: Space.s4) {
                    Text(tools.count == 1 ? "1 step" : "\(tools.count) steps")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .foregroundStyle(.secondary)
                .frame(height: Height.h24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tools.count == 1 ? "1 step" : "\(tools.count) steps")
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tools.compactMap(Row.init)) { $0 }
                }
                .padding(.leading, Space.s12)
                .transition(.opacity)
            } else if let current, current.result == nil {
                HStack(spacing: Space.s8) {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityLabel("Running")
                    Text(current.arg.isEmpty ? current.tool : current.arg).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("Running").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(height: Height.h24)
            }
        }
        .clipped()
    }

    struct Row: View, Identifiable {
        let id: UInt32
        let tool: String
        let arg: String
        let result: String?
        let failed: Bool

        init?(_ item: ChatItem) {
            guard case let .tool(tool, arg, result, failed, _, _, _) = item.kind else { return nil }
            (id, self.tool, self.arg, self.result, self.failed) = (item.id, Self.name(tool), arg, result, failed)
        }

        /// Short names, so they fit the column (the canvas's "Search", not "Grep").
        static func name(_ tool: String) -> String {
            switch tool {
            case "Grep", "Glob": "Search"
            case "WebFetch", "WebSearch": "Web"
            case "Task", "Agent": "Agent"
            case "TodoWrite": "Plan"
            case "MultiEdit", "NotebookEdit": "Edit"
            default: tool
            }
        }

        var body: some View {
            HStack(spacing: Space.s8) {
                Text(tool).fontWeight(.semibold).frame(width: 44, alignment: .leading).lineLimit(1)
                Text(arg).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(result ?? "").foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
            }
            .font(.system(size: 12))
            .frame(height: Height.h24)
        }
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
                Button("Open in Editor") { NSWorkspace.shared.open(URL(fileURLWithPath: file)) }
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
