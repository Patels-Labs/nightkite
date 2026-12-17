import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// Copy, with an answer: the glyph turns into a check in ink, `copied` holds for 1.5 s (so a label can say
/// "Copied"), and the glint sweeps once — copying commits, the design system's own example of a committed action.
struct CopyButton: View {
    let text: () -> String
    @Binding var copied: Bool
    var help = "Copy"
    @State private var glints = 0

    var body: some View {
        Button(action: copy) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 13))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(copied ? AnyShapeStyle(Ink.ink.color) : AnyShapeStyle(.secondary))
                .frame(width: Height.h24, height: Height.h24)
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.xs))
        .glint(trigger: glints, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
        .help(copied ? "Copied" : help)
        .accessibilityLabel(copied ? "Copied" : help)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(), forType: .string)
        withAnimation(Motion.quick.animation) { copied = true }
        glints += 1
        let mine = glints
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if glints == mine { withAnimation(Motion.quick.animation) { copied = false } }
        }
    }
}

/// A 24 pt glyph button in an action row: 6% fill on hover, 0.97 when pressed.
struct ActionButton: View {
    let symbol: String
    let help: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: Height.h24, height: Height.h24)
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.xs))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .help(help)
        .accessibilityLabel(help)
    }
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
                Button { withAnimation(Motion.smooth.animation) { open.toggle() } } label: {
                    HStack(spacing: Space.s4) {
                        Text(title)
                        if !text.isEmpty { Image(systemName: "chevron.right").font(.system(size: 13)).rotationEffect(.degrees(open ? 90 : 0)) }
                    }
                    .foregroundStyle(.secondary)
                    .frame(height: Height.h24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(text.isEmpty)
                .accessibilityValue(open ? "expanded" : "collapsed")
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
            if let retry { Button("Try Again", action: retry).buttonStyle(QuietCapsuleButtonStyle()) }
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
        Button(action: jump) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .medium))
                Text(new > 0 ? "\(new) new" : "Latest").font(.system(size: 12))
            }
            .padding(.leading, Space.s8)
            .padding(.trailing, Space.s12)
            .frame(height: Height.h28)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .help("Go to the end")
    }
}

/// Image previews sent as base64.
enum Preview {
    static func image(_ base64: String) -> NSImage? {
        Data(base64Encoded: base64).flatMap(NSImage.init(data:))
    }
}
