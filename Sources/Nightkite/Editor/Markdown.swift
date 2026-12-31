// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// Markdown as native text: headings, paragraphs, lists, quotes, fenced code and rules; inline styles by Foundation.
/// ponytail: no tables or nested lists yet; swift-markdown when a document needs them.
struct MarkdownView: View {
    let text: String
    /// A chat reply: single line breaks are kept rather than joined, and code is a tile with Copy.
    var chat = false

    enum Block: Equatable {
        case heading(Int, String), paragraph(String), item(String, String), quote(String), code(String, lang: String = ""), rule
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            ForEach(Array(Self.blocks(text, breaks: chat).enumerated()), id: \.offset) { i, b in Row(block: b, first: i == 0, chat: chat).equatable() }
        }
        .lineSpacing(4)
        .textSelection(.enabled)
        .tint(Ink.ink.color)  // links in the accent
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One block, drawn again only when it changes: a reply that's streaming parses its last paragraph, not all of them.
    private struct Row: View, Equatable {
        let block: Block
        let first: Bool
        let chat: Bool

        var body: some View {
            switch block {
            case let .heading(level, t):
                LinkText(text: inlineMarkdown(t)).font(.system(size: level == 1 ? 20 : level == 2 ? 15 : 13, weight: .semibold))
                    .padding(.top, first || level == 1 ? 0 : Space.s12)
                    .accessibilityAddTraits(.isHeader)
            case let .paragraph(t):
                LinkText(text: inlineMarkdown(t))
            case let .item(mark, t):
                HStack(alignment: .firstTextBaseline, spacing: Space.s8) {
                    Text(mark).foregroundStyle(.secondary).frame(minWidth: 12, alignment: .trailing)
                    LinkText(text: inlineMarkdown(t))
                }
                .padding(.leading, Space.s16)
            case let .quote(t):
                LinkText(text: inlineMarkdown(t)).foregroundStyle(.secondary).padding(.leading, Space.s12)
                    .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
            case let .code(t, lang) where chat:
                CodeTile(code: t, language: lang)
            case let .code(t, _):
                Text(t).font(.system(size: 12, design: .monospaced)).lineSpacing(4).padding(.leading, Space.s16)
            case .rule:
                Divider()
            }
        }
    }

    nonisolated static func blocks(_ text: String, breaks: Bool = false) -> [Block] {
        var out: [Block] = [], para: [String] = [], fence: [String]? = nil, lang = ""
        func flush() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: breaks ? "\n" : " "))); para = [] }
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if var f = fence {
                if line.hasPrefix("```") || line.hasPrefix("~~~") { out.append(.code(f.joined(separator: "\n"), lang: lang)); fence = nil } else { fence = nil; f.append(raw); fence = f }  // nil first, so it isn’t copied
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") { flush(); fence = []; lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased(); continue }
            if line.isEmpty { flush(); continue }
            if let h = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"), line[h] == " ", line.distance(from: line.startIndex, to: h) <= 6 {
                flush(); out.append(.heading(line.distance(from: line.startIndex, to: h), String(line[h...]).trimmingCharacters(in: .whitespaces))); continue
            }
            if ["---", "***", "___"].contains(line) { flush(); out.append(.rule); continue }
            if line.hasPrefix("> ") || line == ">" { flush(); out.append(.quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces))); continue }
            if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
                flush(); out.append(.item("•", String(line.dropFirst(2)))); continue
            }
            if let dot = line.firstIndex(where: { !$0.isNumber }), dot != line.startIndex, line[dot] == ".",
               line[line.index(after: dot)...].first == " " {
                flush(); out.append(.item(String(line[...dot]), String(line[line.index(dot, offsetBy: 2)...]))); continue
            }
            if raw.hasPrefix("    ") || raw.hasPrefix("\t") { flush(); out.append(.code(String(raw.drop { $0 == " " || $0 == "\t" }))); continue }
            para.append(line)
        }
        if let f = fence { out.append(.code(f.joined(separator: "\n"), lang: lang)) }
        flush()
        return out
    }
}

/// Text whose links answer the pointer, as links do everywhere else on the Mac: over one, the cursor is a pointing hand
/// and the link is underlined. Selectable text keeps its I-beam over links, so each link gets a clear hit area of its
/// own on top, placed from the text's layout, that owns the hover, the cursor and the click.
struct LinkText: View {
    let text: AttributedString
    /// The link under the pointer, and which of its boxes (a wrapped link has one per line) it's over.
    @State private var hovered: (url: URL, spot: Int)?
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Each run nests the text once more: past some hundreds, plain text whose links work but don’t answer the pointer.
        if text.runs.contains(where: { $0.link != nil }), text.runs.count < 300 {
            text.runs.reduce(Text(verbatim: "")) { all, run in
                var piece = Text(AttributedString(text[run.range]))
                if let url = run.link {
                    piece = piece.underline(url == hovered?.url).customAttribute(LinkMark(url: url))
                }
                return Text("\(all)\(piece)")
            }
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(Self.spots(layouts, proxy).enumerated()), id: \.offset) { i, spot in
                            // `--snapshot-hover-link` tints them, to check where they sit.
                            (Snapshot.hoverLink ? Color.red.opacity(0.3) : Color.clear)
                                .frame(width: spot.rect.width, height: spot.rect.height)
                                .contentShape(Rectangle())
                                // By box, not by link: moving between a wrapped link's lines, the new box's enter can
                                // come before the old one's exit.
                                .onHover { inside in
                                    if inside { hovered = (spot.url, i) } else if hovered?.spot == i { hovered = nil }
                                }
                                .pointerStyle(.link)
                                .onTapGesture { openURL(spot.url) }
                                .accessibilityHidden(true)  // the text's own links are what VoiceOver reads
                                .offset(x: spot.rect.minX, y: spot.rect.minY)  // offset, not position: the box stays its own size
                        }
                    }
                }
            }
            .onChange(of: text) { hovered = nil }  // a streaming reply moved its links out from under a still pointer
        } else {
            Text(text)
        }
    }

    /// Each link run's box, in the overlay's space (a link that wraps has one per line). A little taller than the
    /// glyphs, so the gap between lines isn't dead.
    private static func spots(_ layouts: [Text.LayoutKey.AnchoredLayout], _ proxy: GeometryProxy) -> [(url: URL, rect: CGRect)] {
        layouts.flatMap { anchored in
            let origin = proxy[anchored.origin]
            return anchored.layout.flatMap { line in
                line.compactMap { run in
                    run[LinkMark.self].map { ($0.url, run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0, dy: -2)) }
                }
            }
        }
    }
}

/// Marks a link's run, so the layout says where the links are.
private struct LinkMark: TextAttribute { let url: URL }
