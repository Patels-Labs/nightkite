// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What someone wrote on GitHub, in the parts that show: Markdown without the HTML that GitHub allows in it, pictures
/// (each an address, which nothing here loads), and folded sections.
/// Anyone can write one, so reading it takes time in step with its length, whatever is in it.
public indirect enum PullText: Equatable, Sendable {
    case words(String), table([[String]]), image(alt: String, url: URL), fold(title: String, [PullText])

    public static func read(_ body: String) -> [PullText] {
        var r = Reader()
        for line in body.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) { r.line(String(line)) }
        return r.finish()
    }

    private struct Reader {
        /// The section being read, inside those it's in.
        private var open: [(title: String, parts: [PullText], words: String)] = [("", [], "")]
        private var ignored = 0  // sections nested too deep to fold
        private var inTitle = false, inComment = false
        private var fence: String?
        /// Where a link's words began, unless a picture came since.
        private var link: (start: Int, url: String)?

        mutating func finish() -> [PullText] {
            while open.count > 1 { fold() }
            flush()
            return open[0].parts
        }

        mutating func line(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            if let f = fence {
                put(s + "\n")
                if t.hasPrefix(f) { fence = nil }
                return
            }
            if !inComment, t.hasPrefix("```") || t.hasPrefix("~~~") {
                fence = String(t.prefix(3))
                return put(s + "\n")
            }
            var s = s
            for (from, to) in [("- [ ] ", "- ☐ "), ("- [x] ", "- ☑ "), ("- [X] ", "- ☑ ")] where t.hasPrefix(from) { s = to + t.dropFirst(from.count) }
            if t.hasPrefix("> [!"), t.hasSuffix("]") { s = "> **\(t.dropFirst(4).dropLast().capitalized)**" }
            prose(Array(s))
            put("\n")
        }

        private mutating func put(_ s: String) {
            if inTitle { open[open.count - 1].title += s } else { open[open.count - 1].words += s }
        }

        private mutating func flush() {
            open[open.count - 1].parts += PullText.parts(open[open.count - 1].words)
            open[open.count - 1].words = ""
            link = nil
        }

        private mutating func fold() {
            flush()
            inTitle = false
            let s = open.removeLast(), title = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
            open[open.count - 1].parts.append(.fold(title: title.isEmpty ? "Details" : title, s.parts))
        }

        private mutating func image(_ alt: String, _ address: String) {
            guard let url = URL(string: address), url.scheme == "https", url.host() != nil else { return }
            inTitle = false
            flush()
            open[open.count - 1].parts.append(.image(alt: alt, url: url))
        }

        private mutating func prose(_ c: [Character]) {
            var i = 0, plain = 0
            // Where each was found last, looking from where: until that's passed, it's still the next one, or there's none.
            var last: [String: (from: Int, at: Int?)] = [:]
            func find(_ what: String, _ from: Int) -> Int? {
                if let l = last[what], from >= l.from, l.at.map({ from <= $0 }) ?? true { return l.at }
                let w = Array(what)
                var j = from
                while j + w.count <= c.count { if c[j] == w[0], w.count == 1 || c[j + 1] == w[1], w.count < 3 || c[j + 2] == w[2] { last[what] = (from, j); return j }; j += 1 }
                last[what] = (from, nil)
                return nil
            }
            func text(_ a: Int, _ b: Int) -> String { a < b ? String(c[a..<b]) : "" }
            if inComment {
                guard let end = find("-->", 0) else { return }
                inComment = false
                i = end + 3
                plain = i
            }
            while i < c.count {
                switch c[i] {
                case "`":
                    i = find("`", i + 1).map { $0 + 1 } ?? i + 1
                case "!" where i + 1 < c.count && c[i + 1] == "[":
                    guard let mid = find("](", i + 2), let end = find(")", mid + 2) else { i += 1; continue }
                    // One that's a link: its picture is what matters.
                    let linked = i > plain && c[i - 1] == "["
                    put(text(plain, linked ? i - 1 : i))
                    image(text(i + 2, mid), text(mid + 2, end).split(separator: " ").first.map(String.init) ?? "")
                    i = end + 1
                    if linked, i + 1 < c.count, c[i] == "]", c[i + 1] == "(", let e = find(")", i) { i = e + 1 }
                    plain = i
                case "<" where i + 3 < c.count && c[i + 1] == "!" && c[i + 2] == "-" && c[i + 3] == "-":
                    put(text(plain, i))
                    guard let end = find("-->", i + 4) else { inComment = true; return }
                    i = end + 3
                    plain = i
                case "<":
                    let closing = i + 1 < c.count && c[i + 1] == "/", from = closing ? i + 2 : i + 1
                    var j = from
                    while j < c.count, j - from < 11, c[j].isASCII, c[j].isLetter || c[j].isNumber { j += 1 }
                    let name = text(from, j).lowercased()
                    guard PullText.known.contains(name), j < c.count, c[j] == ">" || c[j] == "/" || c[j].isWhitespace, let end = find(">", j) else { i += 1; continue }
                    put(text(plain, i))
                    tag(name, closing, text(j, end))
                    i = end + 1
                    plain = i
                default: i += 1
                }
            }
            put(text(plain, c.count))
        }

        private mutating func tag(_ name: String, _ closing: Bool, _ attributes: String) {
            switch name {
            case "details":
                // Four deep is as far as it folds: a page of nothing but these mustn't nest views without end.
                if closing { if ignored > 0 { ignored -= 1 } else if open.count > 1 { fold() } } else if open.count > 4 { ignored += 1 } else { flush(); open.append(("", [], "")) }
            case "summary": if open.count > 1, ignored == 0 { inTitle = !closing }
            case "img": image(PullText.attribute("alt", attributes) ?? "", PullText.attribute("src", attributes) ?? "")
            case "a":
                if !closing { link = PullText.attribute("href", attributes).map { (open[open.count - 1].words.utf8.count, $0) }; return }
                guard let l = link, !inTitle else { return }
                link = nil
                let words = open[open.count - 1].words, at = words.utf8.index(words.startIndex, offsetBy: min(l.start, words.utf8.count))
                let said = words[at...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !said.isEmpty { open[open.count - 1].words = words[..<at] + "[\(said)](\(l.url))" }
            case "br": put("\n")
            case "hr": put("\n\n---\n\n")
            case "li": put(closing ? "\n" : "\n- ")
            case "b", "strong": put("**")
            case "i", "em": put("*")
            case "code", "kbd", "samp", "tt": put("`")
            case "td", "th": put(" ")
            case "h1", "h2", "h3", "h4", "h5", "h6": put(closing ? "\n\n" : "\n\n" + String(repeating: "#", count: Int(name.suffix(1))!) + " ")
            case "p", "div", "table", "tr", "ul", "ol", "blockquote", "center", "pre": put("\n\n")
            default: break
            }
        }
    }

    private static let known: Set<String> = ["details", "summary", "img", "a", "br", "hr", "li", "b", "strong", "i", "em", "code", "kbd", "samp", "tt", "td", "th", "h1", "h2", "h3", "h4", "h5", "h6",
                                             "p", "div", "table", "tr", "ul", "ol", "blockquote", "center", "pre", "span", "sub", "sup", "small", "u", "ins", "del", "s", "font", "picture", "source", "thead", "tbody"]

    private static func attribute(_ name: String, _ s: String) -> String? {
        guard let r = s.range(of: " \(name)=", options: .caseInsensitive), let quote = s[r.upperBound...].first, quote == "\"" || quote == "'" else { return nil }
        let rest = s[r.upperBound...].dropFirst()
        return rest.firstIndex(of: quote).map { String(rest[..<$0]).replacingOccurrences(of: "&amp;", with: "&") }
    }

    /// Words and the tables among them, whose first row is their heading.
    private static func parts(_ s: String) -> [PullText] {
        var out: [PullText] = [], words: [Substring] = [], rows: [[String]] = [], size = 0, fence: Substring?
        func end() {
            let w = words.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !w.allSatisfy(\.isWhitespace) { out.append(.words(w)) }
            (words, size) = ([], 0)
        }
        func endTable() {
            if !rows.isEmpty { out.append(.table(rows)) }
            rows = []
        }
        var cellsLeft = 1000
        for l in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = l.drop { $0 == " " }
            let code = fence != nil
            if let f = fence { if t.hasPrefix(f) { fence = nil } } else if t.hasPrefix("```") || t.hasPrefix("~~~") { fence = t.prefix(3) }
            guard fence == nil, t.hasPrefix("|") else {
                endTable()
                // Long writing comes in pieces, broken between paragraphs, so a view can draw only those in sight.
                if !code, size > 600, words.last?.isEmpty == true, !t.isEmpty, l.first != " ", t.first != "#" { end() }
                if !code, size > 6000, !t.isEmpty { end() }  // nobody writes a paragraph that long, but anybody could
                var l = l
                while !code, fence == nil, l.utf8.count > 6000 {
                    let at = l.index(l.startIndex, offsetBy: 3000, limitedBy: l.endIndex) ?? l.endIndex, space = l[..<at].lastIndex(of: " ") ?? at
                    let cut = space == l.startIndex ? at : space
                    words.append(l[..<cut])
                    end()
                    l = l[cut...]
                }
                words.append(l)
                size += l.utf8.count + 20
                continue
            }
            end()
            var cells = t.replacingOccurrences(of: "\\|", with: "\u{0}").split(separator: "|", omittingEmptySubsequences: false).dropFirst()
                .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{0}", with: "|") }
            if cells.last?.isEmpty == true { cells.removeLast() }
            // More than anyone reads here; every cell is a view.
            cells = Array(cells.prefix(min(30, cellsLeft)))
            cellsLeft -= cells.count
            // Under the heading, a row of dashes.
            if !cells.isEmpty, !cells.allSatisfy({ $0.contains("-") && $0.allSatisfy { "-:".contains($0) } }) { rows.append(cells) }
        }
        endTable()
        end()
        return out
    }
}
