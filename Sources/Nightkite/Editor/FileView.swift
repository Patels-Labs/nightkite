// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// A file tab: code in the editor, Markdown beside its preview, a notebook as cells. Changes an agent makes while it's
/// open reload in place (marked in the gutter); with unsaved edits of yours, a banner asks which to keep.
struct FileView: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    let path: String
    @State private var doc: FileDoc
    @State private var cursor = (line: 1, column: 1)
    @State private var comparing = false
    @State private var failure: String?

    init(daemon: Daemon, workspace: Workspace, folder: Folder, path: String) {
        self.daemon = daemon
        self.workspace = workspace
        self.folder = folder
        self.path = path
        _doc = State(initialValue: FileDoc.doc(URL(fileURLWithPath: folder.path).appending(path: path)))
    }

    enum Kind { case code, markdown, notebook }

    static func kind(_ path: String) -> Kind {
        switch (path as NSString).pathExtension.lowercased() {
        case "md", "markdown", "mdx": .markdown
        case "ipynb": .notebook
        default: .code
        }
    }

    private var text: Binding<String> {
        Binding(get: { doc.text }, set: { doc.text = $0; if !doc.marked.isEmpty { doc.clearMarks() } })
    }

    var body: some View {
        Group {
            if let problem = doc.problem {
                VStack(spacing: Space.s12) {
                    Text("Can’t open \((path as NSString).lastPathComponent) here").nightText(.title)
                    Text(problem).nightText(.body).foregroundStyle(.secondary)
                    if FileManager.default.fileExists(atPath: doc.url.path) {
                        Button("Open in Default App") { NSWorkspace.shared.open(doc.url) }.prominentButton()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // The tiles stand at once; the text fades in when its read lands, so nothing jumps into place.
                switch Self.kind(path) {
                case .code: tile { editor }
                case .markdown: markdown
                case .notebook: if doc.loaded { NotebookView(doc: doc).transition(.opacity) } else { Color.clear }
                }
            }
        }
        .animation(Motion.quick.animation, value: doc.loaded)
        .padding(EdgeInsets(top: 88, leading: Space.s8, bottom: Space.s8, trailing: Space.s8))
        .overlay(alignment: .top) {
            if doc.disk != nil { banner.padding(EdgeInsets(top: 88 + Space.s8, leading: Space.s16, bottom: 0, trailing: Space.s16)) }
        }
        .overlay(alignment: .bottom) { if doc.loaded, doc.problem == nil, Self.kind(path) != .notebook || doc.dirty { pill } }
        .animation(Motion.snap.animation, value: doc.disk != nil)
        .background {
            Button("Save") { save() }.keyboardShortcut("s").opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .sheet(isPresented: $comparing) { CompareSheet(doc: doc, name: path) }
    }

    private func tile<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous))
    }

    private var editor: some View {
        CodeEditor(text: text, marked: doc.marked, editable: doc.loaded, label: (path as NSString).lastPathComponent, language: (path as NSString).pathExtension) { l, c in cursor = (l, c) }
            .opacity(doc.loaded ? 1 : 0)
    }

    @ViewBuilder private var markdown: some View {
        let mode = workspace.markdownModes[Workspace.file(folder.id, path)] ?? .split
        HStack(spacing: Space.s8) {
            if mode != .preview { tile { editor } }
            if mode != .source {
                tile {
                    ScrollView {
                        MarkdownView(text: doc.text).nightText(.body).padding(EdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24))
                            .opacity(doc.loaded ? 1 : 0)
                    }
                    .scrollIndicators(.never)
                }
            }
        }
    }

    /// Someone else changed the file while you had unsaved edits.
    private var banner: some View {
        let entry = daemon.files[folder.id]?.tree.entries.first { $0.path == path }
        let who = entry?.by.last.flatMap { id in daemon.sessions.first { $0.id == id }?.title }
        // Line spans only for files small enough to diff on every keystroke.
        let small = doc.text.utf8.count < 200_000
        let theirs = small ? doc.disk.map { FileDoc.changedLines(from: doc.saved, to: $0) } ?? [] : []
        let mine = small ? FileDoc.changedLines(from: doc.saved, to: doc.text) : []
        return HStack(spacing: Space.s8) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(who.map { "\($0) also changed this file" } ?? "This file changed on disk").fontWeight(.semibold).lineLimit(1)
                Text(theirs.isEmpty ? "It changed on disk while you had unsaved edits." : "\(FileDoc.span(theirs).capitalizedFirst) changed on disk while you had unsaved edits\(mine.isEmpty ? "" : " on \(FileDoc.span(mine))").")
                    .nightText(.footnote).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Keep Mine") { doc.keepMine() }.quietButton()
            Button(who == nil ? "Take Theirs" : "Take Agent’s") { doc.takeTheirs() }.quietButton()
            Button("Compare") { comparing = true }.prominentButton()
        }
        .nightText(.body)
        .padding(EdgeInsets(top: Space.s8, leading: Space.s16, bottom: Space.s8, trailing: Space.s8))
        .frame(minHeight: Height.h44)
        .glassSurface(radius: Radius.md)
        .transition(.scale(scale: Scale.appear, anchor: .top).combined(with: .opacity))
        .onAppear { announce("\(who ?? "Something else") changed this file while you had unsaved edits. Keep yours, take theirs, or compare.", urgent: true) }
    }

    private var pill: some View {
        HStack(spacing: Space.s12) {
            if Self.kind(path) != .notebook {
                Text("Ln \(cursor.line), Col \(cursor.column)")
                Text(Self.language(path))
                Text(Self.indent(doc.text))
            }
            if let failure { Text(failure).foregroundStyle(.red) } else { Text(doc.dirty ? "Edited · ⌘S to save" : "Saved") }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, Space.s12)
        .frame(height: Height.h28)
        .glassSurface(radius: Height.h28 / 2)
        .padding(.bottom, Space.s8 + Space.s12)
    }

    private func save() {
        do {
            try doc.save()
            failure = nil
        } catch is FileDoc.Changed {
            failure = nil  // the banner says what happened
        } catch {
            failure = "Couldn’t save: \(error.localizedDescription)"
        }
    }

    static func language(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        let names = ["rs": "Rust", "swift": "Swift", "ts": "TypeScript", "tsx": "TypeScript", "js": "JavaScript", "jsx": "JavaScript", "mjs": "JavaScript",
                     "py": "Python", "go": "Go", "rb": "Ruby", "json": "JSON", "toml": "TOML", "yml": "YAML", "yaml": "YAML", "md": "Markdown",
                     "sh": "Shell", "zsh": "Shell", "bash": "Shell", "c": "C", "h": "C", "cpp": "C++", "hpp": "C++", "m": "Objective-C", "java": "Java",
                     "kt": "Kotlin", "css": "CSS", "html": "HTML", "sql": "SQL", "ipynb": "Notebook", "txt": "Plain Text"]
        return names[ext] ?? (ext.isEmpty ? "Plain Text" : ext.uppercased())
    }

    /// How the file indents: by its indented lines' smallest step.
    static func indent(_ text: String) -> String {
        var smallest = Int.max, tabs = 0, spaces = 0
        for line in text.split(separator: "\n", maxSplits: 2000, omittingEmptySubsequences: true).prefix(2000) {
            if line.first == "\t" { tabs += 1; continue }
            let n = line.prefix { $0 == " " }.count
            if n > 0, n < line.count { spaces += 1; smallest = min(smallest, n) }
        }
        if tabs > spaces { return "Tabs" }
        return smallest == Int.max ? "4 spaces" : smallest == 1 ? "1 space" : "\(min(smallest, 8)) spaces"
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// Yours against what's on disk, line by line.
private struct CompareSheet: View {
    let doc: FileDoc
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rows = Self.rows(doc.text, doc.disk ?? doc.text)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Yours against what’s on disk").nightText(.title)
                Text(name).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
            }
            .padding(Space.s16)
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                        HStack(spacing: 0) {
                            Text(r.sign == "-" ? "yours" : r.sign == "+" ? "disk" : "").foregroundStyle(.secondary).frame(width: 52, alignment: .trailing).padding(.trailing, Space.s12)
                            Text(r.text).foregroundStyle(r.sign == "+" ? Diff.added : r.sign == "-" ? Diff.removed : .primary).fixedSize()
                            Spacer(minLength: 0)
                        }
                        .frame(height: 20)
                        .background(r.sign == "+" ? Diff.addedFill : r.sign == "-" ? Diff.removedFill : .clear)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
            }
            .background(Surface.tile)
            HStack(spacing: Space.s8) {
                Spacer()
                Button("Keep Mine") { doc.keepMine(); dismiss() }.quietButton()
                Button("Take Theirs") { doc.takeTheirs(); dismiss() }.quietButton()
                Button("Done") { dismiss() }.prominentButton().keyboardShortcut(.defaultAction)
            }
            .padding(Space.s16)
        }
        .nightText(.body)
        .frame(width: 760, height: 540)
    }

    /// A unified walk: lines only in yours ("-"), only on disk ("+"), and in both (" ").
    static func rows(_ mine: String, _ theirs: String) -> [(sign: Character, text: String)] {
        let a = mine.components(separatedBy: "\n"), b = theirs.components(separatedBy: "\n")
        let diff = b.difference(from: a)
        var gone = Set<Int>(), added = Set<Int>()
        for c in diff {
            switch c {
            case let .remove(o, _, _): gone.insert(o)
            case let .insert(o, _, _): added.insert(o)
            }
        }
        var out: [(Character, String)] = [], i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, gone.contains(i) { out.append(("-", a[i])); i += 1 }
            else if j < b.count, added.contains(j) { out.append(("+", b[j])); j += 1 }
            else { if j < b.count { out.append((" ", b[j])) }; i += 1; j += 1 }
        }
        return out
    }
}
