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
    @FocusState private var composing: Bool

    public init(remote: Remote, session: Session) {
        self.remote = remote
        self.session = session
    }

    private var folder: Folder? { remote.folder(session.folder) }
    /// Sending is for between turns; the Mac refuses it otherwise.
    private var canSend: Bool { session.state == .idle || session.state == .ended }

    public var body: some View {
        let blocks = Block.from(remote.chats[session.id] ?? [])
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if blocks.isEmpty && remote.chats[session.id] != nil {
                    Text("\(session.agent.name) is ready in \(folder?.name ?? "this folder"). What should it do?")
                        .font(P.foot).foregroundStyle(P.secondary).frame(maxWidth: .infinity)
                }
                ForEach(blocks) { b in
                    block(b, last: b.id == blocks.last?.id)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
                if session.state == .working, !runningShown(blocks) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).frame(width: 20, height: 20)
                        Text("\(session.agent.name) is working").font(P.sub).foregroundStyle(P.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .animation(P.quick, value: blocks.map(\.id))
        }
        .scrollIndicators(.never)
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .background(P.ground)
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .onAppear { remote.follow(session.id) }
        .onDisappear { remote.unfollow(session.id) }
    }

    @ViewBuilder private func block(_ b: Block, last: Bool) -> some View {
        switch b.kind {
        case let .user(text):
            Text(text)
                .font(P.body)
                .textSelection(.enabled)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(P.fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: 300, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("You: \(text)")
        case let .text(text):
            Text(Self.markdown(text))
                .font(P.body)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case let .tools(tools):
            Steps(tools: tools, open: open.contains(b.id), running: last && session.state == .working) {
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
        }
    }

    /// Whether the last fold already shows what's running.
    private func runningShown(_ blocks: [Block]) -> Bool {
        guard case let .tools(t)? = blocks.last?.kind, case let .tool(_, _, result, _, _, _, _)? = t.last?.kind else { return false }
        return result == nil
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(session.state == .ended ? "Message \(session.agent.name) to pick up where it left off" : "Reply to \(session.agent.name)", text: $draft, axis: .vertical)
                .font(P.body)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($composing)
                .onSubmit(send)
                .padding(.trailing, 10)
            HStack(spacing: 8) {
                if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed).lineLimit(2) }
                Spacer(minLength: 0)
                if canSend {
                    Button(action: send) {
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
                    .accessibilityLabel("Stop \(session.agent.name)")
                }
            }
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 6, trailing: 6))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        draft = ""
        failure = nil
        Task {
            if let m = await remote.send(text, to: session.id) {
                failure = m
                draft = draft.isEmpty ? text : text + "\n" + draft  // give it back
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

/// A run of tool calls under one line that opens it; what's running now shows under it.
private struct Steps: View {
    let tools: [ChatItem]
    let open: Bool
    let running: Bool
    let toggle: () -> Void

    private struct Row: Identifiable {
        let id: UInt32, tool: String, arg: String, result: String?, failed: Bool
        init?(_ item: ChatItem) {
            guard case let .tool(tool, arg, result, failed, _, _, _) = item.kind else { return nil }
            (id, self.tool, self.arg, self.result, self.failed) = (item.id, Block.toolName(tool), arg, result, failed)
        }
    }

    var body: some View {
        let rows = tools.compactMap(Row.init)
        let current = running ? rows.last : nil
        VStack(alignment: .leading, spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 4) {
                    Text(rows.count == 1 ? "1 step" : "\(rows.count) steps")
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
                    ForEach(rows) { r in
                        HStack(spacing: 8) {
                            Text(r.tool).font(P.foot.weight(.semibold)).frame(width: 52, alignment: .leading).lineLimit(1)
                            Text(r.arg).font(P.monoSmall).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(r.result ?? "").font(P.monoSmall).foregroundStyle(r.failed ? P.removed : P.added).lineLimit(1)
                        }
                        .frame(height: 28)
                    }
                }
                .padding(.leading, 12)
                .transition(.opacity)
            } else if let current, current.result == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).frame(width: 20, height: 20)
                    Text(current.arg.isEmpty ? current.tool : current.arg).font(P.mono).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("Running").font(P.foot).foregroundStyle(P.secondary)
                }
            }
        }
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
