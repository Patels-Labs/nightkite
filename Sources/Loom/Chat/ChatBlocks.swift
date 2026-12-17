import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// An action under a message: LoomKit's small icon button, dimmed when it can't run.
struct ActionButton: View {
    let symbol: String
    let help: String
    var enabled = true
    let action: () -> Void
    var body: some View { IconButton(symbol, help: help, small: true, action: action).disabled(!enabled) }
}

/// The end of a turn: how long it worked and on which model, then Copy for the whole reply (as Markdown).
/// The latest turn shows Copy; older ones on hover.
struct TurnFooter: View {
    let text: String
    let reply: String
    let latest: Bool
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            Text(text).loomText(.footnote).padding(.trailing, 6)
            if copied { Text("Copied").font(LoomFont.footnote.font).foregroundStyle(Ink.ink.color).transition(.opacity) }
            if !reply.isEmpty {
                CopyButton(text: { reply }, copied: $copied, help: "Copy reply")
                    .opacity(latest || hovering || copied ? 1 : 0)
            }
        }
        .frame(height: Height.h24)
        .padding(.top, -Space.s8)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(Motion.snap.animation) { hovering = h } }
        .animation(Motion.quick.animation, value: copied)
    }
}

/// Claude thinking. Live: a spinner, how long, and its latest line underneath. Done: one line that opens to the
/// thinking, in a card, in secondary text (its notes, not its answer).
struct ThinkingBlock: View {
    let text: String
    let took: UInt32
    let live: Bool
    @State private var open = false
    @State private var since = Date()

    var body: some View {
        if live {
            VStack(alignment: .leading, spacing: Space.s4) {
                HStack(spacing: Space.s8) {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityHidden(true)
                    Text("Thinking")
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in Text(Block.took(ctx.date.timeIntervalSince(since))).monospacedDigit() }
                }
                .foregroundStyle(.secondary)
                .frame(height: Height.h24)
                if let line = text.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                    Text(line).loomText(.footnote).lineLimit(1).truncationMode(.head).padding(.leading, Space.s24)
                        .contentTransition(.opacity)
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            let title = took >= 1000 ? "Thought for \(Block.took(Double(took) / 1000))" : took > 0 ? "Thought for a moment" : "Thought"
            VStack(alignment: .leading, spacing: Space.s4) {
                if text.isEmpty {
                    Text(title).foregroundStyle(.secondary).frame(height: Height.h24)
                } else {
                    FoldHeader(title, open: open) { withAnimation(Motion.smooth.animation) { open.toggle() } }
                }
                if open {
                    Text(text)
                        .foregroundStyle(.secondary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(.horizontal, Space.s12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardSurface()
                        .transition(.opacity)
                }
            }
            .clipped()
        }
    }
}

/// A question you answered, kept as one line: what it was about, and whether you allowed it.
struct AnsweredRow: View {
    let allowed: Bool
    let what: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: allowed ? "checkmark" : "xmark").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(allowed ? Diff.added : Diff.removed)
            Text(allowed ? "Allowed" : "Denied")
            Text("· \(what)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .frame(height: Height.h24)
        .accessibilityElement(children: .combine)
    }
}

/// A turn that went wrong, in words, with Try Again (your last message, sent again).
struct ErrorRow: View {
    let text: String
    let retry: (() -> Void)?

    var body: some View {
        HStack(spacing: Space.s8) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(Diff.removed)
            Text(text).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            if let retry { Button("Try Again", action: retry).quietButton() }
        }
        .accessibilityElement(children: .contain)
    }
}

/// A code block in a reply: a tile with its language and Copy, highlighted like the editor. Long lines scroll
/// sideways inside it.
struct CodeTile: View {
    let code: String
    let language: String
    @State private var copied = false
    @State private var spans: [Highlighter.Span] = []
    @State private var token = Token()
    final class Token {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s4) {
                Text(language.isEmpty ? "code" : language).loomText(.footnote)
                Spacer(minLength: 0)
                if copied { Text("Copied").font(LoomFont.footnote.font).foregroundStyle(Ink.ink.color).transition(.opacity) }
                CopyButton(text: { code }, copied: $copied, help: "Copy code")
            }
            .padding(.leading, Space.s12)
            .padding(.trailing, Space.s4)
            .frame(height: 34)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlighted)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Space.s12)
                    .padding(.bottom, Space.s12)
            }
        }
        .tileSurface()
        .animation(Motion.quick.animation, value: copied)
        .onAppear(perform: highlight)
        .onChange(of: code) { highlight() }
    }

    private var highlighted: AttributedString {
        var a = AttributedString(code)
        let ns = code as NSString
        for s in spans where s.range.location + s.range.length <= ns.length {
            guard let kind = Syntax(rawValue: s.kind), let r = Range(s.range, in: code), let ar = Range(r, in: a) else { continue }
            a[ar].foregroundColor = Color(nsColor: kind.color)
        }
        return a
    }

    private func highlight() {
        guard let ext = Self.ext[language] ?? (language.isEmpty ? nil : language) else { return }
        Highlighter.shared.spans(from: token, ext: ext, text: code) { s in spans = s ?? [] }
    }

    /// A fence's language as the file extension the highlighter knows it by.
    private static let ext = ["rust": "rs", "python": "py", "javascript": "js", "typescript": "ts", "tsx": "tsx", "jsx": "jsx", "bash": "sh",
                              "shell": "sh", "zsh": "sh", "console": "sh", "ruby": "rb", "kotlin": "kt", "markdown": "md", "yaml": "yml",
                              "csharp": "cs", "c++": "cpp", "objective-c": "m", "golang": "go", "html": "html", "css": "css", "json": "json"]
}

/// A new chat: who's ready where, and the two things to know.
struct EmptyChat: View {
    let who: String
    let folder: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkle").font(.system(size: 18)).foregroundStyle(.secondary)
                .frame(width: 36, height: 36).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.smMax, style: .continuous))
            Text("\(who) is ready in \(folder)").fontWeight(.semibold)
            Text("Describe a task, / for commands, @ to point at a file.").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.bottom, Space.s20)
    }
}

/// Scrolled up while the agent writes: a glass capsule that counts what's new; clicking glides to the end.
struct JumpToLatest: View {
    let new: Int
    let jump: () -> Void

    var body: some View {
        Button(action: jump) { Label(new > 0 ? "\(new) new" : "Latest", systemImage: "arrow.down") }
            .quietButton(small: true)
            .help("Go to the end")
    }
}

/// Image previews sent as base64.
enum Preview {
    static func image(_ base64: String) -> NSImage? {
        Data(base64Encoded: base64).flatMap(NSImage.init(data:))
    }
}
