// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import SwiftUI

/// A Jupyter notebook as cells: Markdown rendered, code in the code font with its outputs from the file (text,
/// images). Click a cell to edit it. No kernel: running is the agent's job.
struct NotebookView: View {
    let doc: FileDoc
    @State private var nb: [String: Any]?
    /// The text `nb` was read from, so a reload from disk is noticed.
    @State private var read: String?
    @State private var chosen: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s12) {
                if let cells = nb?["cells"] as? [[String: Any]] {
                    ForEach(Array(cells.enumerated()), id: \.offset) { i, cell in
                        cellView(i, cell)
                    }
                    HStack(spacing: Space.s8) {
                        Button("+ Code") { add("code") }.quietButton(small: true)
                        Button("+ Markdown") { add("markdown") }.quietButton(small: true)
                        Spacer(minLength: 0)
                        Text("Outputs are from the last saved run. Ask the agent to rerun.").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Space.s16)
                } else if read != nil {
                    Text("This notebook isn’t valid JSON. Open it as text to fix it.").nightText(.footnote).padding(Space.s16)
                }
            }
            .frame(width: 760)
            .padding(.vertical, Space.s12)
            .padding(.bottom, 60)  // room above the status pill
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .nightText(.body)
        .onChange(of: doc.text, initial: true) {
            guard doc.text != read else { return }
            read = doc.text
            nb = (try? JSONSerialization.jsonObject(with: Data(doc.text.utf8))) as? [String: Any]
        }
    }

    @ViewBuilder private func cellView(_ i: Int, _ cell: [String: Any]) -> some View {
        let type = cell["cell_type"] as? String ?? "code"
        let source = Self.text(cell["source"])
        let on = chosen == i
        Group {
            if type == "markdown", !on {
                MarkdownView(text: source.isEmpty ? "*Empty Markdown cell*" : source).padding(.horizontal, Space.s16)
            } else {
                VStack(alignment: .leading, spacing: Space.s8) {
                    HStack(alignment: .top, spacing: Space.s12) {
                        if type == "code" {
                            Text((cell["execution_count"] as? Int).map { "[\($0)]" } ?? "[ ]").foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
                        }
                        if on {
                            TextEditor(text: Binding(get: { source }, set: { set(i, source: $0) })).accessibilityLabel("Cell \(i + 1) source")
                                .scrollContentBackground(.hidden)
                                .scrollDisabled(true)
                                .frame(minHeight: 20)
                        } else {
                            Text(source).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.system(size: 12, design: type == "code" ? .monospaced : .default))
                    .lineSpacing(4)
                    if type == "code" { outputs(cell["outputs"] as? [[String: Any]] ?? []).padding(.leading, 40) }
                }
                .padding(EdgeInsets(top: Space.s12, leading: Space.s16, bottom: Space.s12, trailing: Space.s16))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
            }
        }
        .overlay {
            if on { RoundedRectangle(cornerRadius: Radius.lg, style: .continuous).strokeBorder(Ink.ink.color, lineWidth: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture { chosen = i }
        .accessibilityElement(children: on ? .contain : .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(on ? "" : "Edit this cell")
        .accessibilityAction { chosen = i }
    }

    @ViewBuilder private func outputs(_ outs: [[String: Any]]) -> some View {
        ForEach(Array(outs.enumerated()), id: \.offset) { _, o in
            let data = o["data"] as? [String: Any] ?? [:]
            if let png = data["image/png"].map(Self.text), let d = Data(base64Encoded: png, options: .ignoreUnknownCharacters), let img = NSImage(data: d) {
                Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: min(img.size.width, 640), alignment: .leading)
            } else if o["output_type"] as? String == "error" {
                Text("\(o["ename"] as? String ?? "Error"): \(o["evalue"] as? String ?? "")").font(.system(size: 12, design: .monospaced)).foregroundStyle(.red)
            } else {
                let t = o["output_type"] as? String == "stream" ? Self.text(o["text"]) : Self.text(data["text/plain"])
                if !t.isEmpty { Text(t).font(.system(size: 12, design: .monospaced)).lineSpacing(4).lineLimit(40).textSelection(.enabled) }
            }
        }
    }

    /// nbformat keeps text as a string or a list of lines.
    static func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        return (v as? [String])?.joined() ?? ""
    }

    private func set(_ i: Int, source: String) {
        guard var all = nb, var cells = all["cells"] as? [[String: Any]], cells.indices.contains(i) else { return }
        cells[i]["source"] = Self.lines(source)
        all["cells"] = cells
        write(all)
    }

    private func add(_ type: String) {
        guard var all = nb, var cells = all["cells"] as? [[String: Any]] else { return }
        var cell: [String: Any] = ["cell_type": type, "metadata": [String: Any](), "source": [String]()]
        if type == "code" { cell["outputs"] = [Any](); cell["execution_count"] = NSNull() }
        cells.append(cell)
        all["cells"] = cells
        write(all)
        chosen = cells.count - 1
    }

    private func write(_ all: [String: Any]) {
        guard let s = Self.serialize(all) else { return }
        nb = all
        read = s
        doc.text = s
    }

    /// Source as nbformat stores it: lines, each but the last keeping its newline.
    static func lines(_ s: String) -> [String] {
        var out = s.components(separatedBy: "\n").map { $0 + "\n" }
        if let last = out.popLast() { let l = String(last.dropLast()); if !l.isEmpty { out.append(l) } }
        return out
    }

    /// JSON as Jupyter writes it (Python's json: keys in code point order, one-space indent, shortest floats,
    /// non-ASCII as is), so a save changes only what you did.
    /// ponytail: Swift switches to exponents sooner than Python (1e15 prints "1e+15", Python "1000000000000000.0");
    /// rare in notebooks, a Python-repr formatter if it bites.
    static func serialize(_ obj: Any) -> String? {
        var out = ""
        guard emit(obj, 0, &out) else { return nil }
        return out + "\n"
    }

    private static func emit(_ v: Any, _ depth: Int, _ out: inout String) -> Bool {
        let pad = String(repeating: " ", count: depth + 1), end = String(repeating: " ", count: depth)
        switch v {
        case is NSNull: out += "null"
        case let s as String: quote(s, &out)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { out += n.boolValue ? "true" : "false" }
            else if CFNumberIsFloatType(n) {
                let d = n.doubleValue
                out += d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : "\(d)"
            } else { out += n.stringValue }  // also past Int64
        case let a as [Any]:
            if a.isEmpty { out += "[]"; break }
            out += "[\n"
            for (i, x) in a.enumerated() {
                out += pad
                guard emit(x, depth + 1, &out) else { return false }
                out += i == a.count - 1 ? "\n" : ",\n"
            }
            out += end + "]"
        case let d as [String: Any]:
            if d.isEmpty { out += "{}"; break }
            out += "{\n"
            let keys = d.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) { $0.value < $1.value } }
            for (i, k) in keys.enumerated() {
                out += pad
                quote(k, &out)
                out += ": "
                guard emit(d[k]!, depth + 1, &out) else { return false }
                out += i == keys.count - 1 ? "\n" : ",\n"
            }
            out += end + "}"
        default: return false
        }
        return true
    }

    private static func quote(_ s: String, _ out: inout String) {
        out += "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            case _ where c.value < 0x20: out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(c)
            }
        }
        out += "\""
    }
}
