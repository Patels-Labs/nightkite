// SPDX-License-Identifier: Apache-2.0
import NightKit
import SwiftUI

/// Markdown as native text: headings, paragraphs, lists, quotes, fenced code and rules; inline styles by Foundation.
/// ponytail: no tables or nested lists yet; swift-markdown when a document needs them.
struct MarkdownView: View {
    let text: String
    /// Keep single line breaks inside a paragraph (chat replies), rather than joining the lines as Markdown does.
    var breaks = false

    /// How a code block is drawn, when not as plain indented text (the chat draws a tile with Copy).
    var code: ((_ text: String, _ language: String) -> AnyView)?

    enum Block: Equatable {
        case heading(Int, String), paragraph(String), item(String, String), quote(String), code(String, lang: String = ""), rule
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            ForEach(Array(Self.blocks(text, breaks: breaks).enumerated()), id: \.offset) { i, b in
                switch b {
                case let .heading(level, t):
                    Text(Self.inline(t)).font(.system(size: level == 1 ? 20 : level == 2 ? 15 : 13, weight: .semibold))
                        .padding(.top, i == 0 || level == 1 ? 0 : Space.s12)
                        .accessibilityAddTraits(.isHeader)
                case let .paragraph(t):
                    Text(Self.inline(t))
                case let .item(mark, t):
                    HStack(alignment: .firstTextBaseline, spacing: Space.s8) {
                        Text(mark).foregroundStyle(.secondary).frame(minWidth: 12, alignment: .trailing)
                        Text(Self.inline(t))
                    }
                    .padding(.leading, Space.s16)
                case let .quote(t):
                    Text(Self.inline(t)).foregroundStyle(.secondary).padding(.leading, Space.s12)
                        .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
                case let .code(t, lang) where code != nil:
                    code?(t, lang)
                case let .code(t, _):
                    Text(t).font(.system(size: 12, design: .monospaced)).lineSpacing(4).padding(.leading, Space.s16)
                case .rule:
                    Divider()
                }
            }
        }
        .lineSpacing(4)
        .textSelection(.enabled)
        .tint(Ink.ink.color)  // links in the accent
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func inline(_ t: String) -> AttributedString {
        (try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t)
    }

    static func blocks(_ text: String, breaks: Bool = false) -> [Block] {
        var out: [Block] = [], para: [String] = [], fence: [String]? = nil, lang = ""
        func flush() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: breaks ? "\n" : " "))); para = [] }
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if var f = fence {
                if line.hasPrefix("```") || line.hasPrefix("~~~") { out.append(.code(f.joined(separator: "\n"), lang: lang)); fence = nil } else { f.append(raw); fence = f }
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
