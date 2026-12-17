import AppKit
import Shuttle

/// `Loom --self-test`: checks the built app without opening a window, prints JSON, exits 0 or 1.
/// Run by ./build.sh on every build, the way Glint's CI ran Glint --self-test.
enum SelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--self-test") else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let checks: [String: Bool] = [
            "bundleID": Bundle.main.bundleIdentifier == "com.heetpatel.loom",
            "version": info["CFBundleShortVersionString"] is String,
            "icon": ["Loom", "LoomDev", "LoomPreview"].contains(info["CFBundleIconName"] as? String ?? ""),
            "helper": FileManager.default.isExecutableFile(atPath: Bundle.main.bundleURL.appending(path: "Contents/Helpers/loomd").path),
            "render": MainActor.assumeIsolated { renders() },
            "importers": Importers.selfTest(),
            "openingSound": Bundle.main.url(forResource: "Opening", withExtension: "m4a") != nil,
            "keymap": Keymap.allCases.allSatisfy { k in Set(Keymap.Command.allCases.map { k.keys($0).caps }).count == Keymap.Command.allCases.count }
                && Keymap.vscode.moved == [.palette, .review]
                && Keymap.Keys(saved: Keymap.Keys(key: "k", modifiers: [.command, .shift]).saved) == Keymap.Keys(key: "k", modifiers: [.command, .shift])
                && !Shortcuts.free(Keymap.Keys(key: "1", modifiers: .command), for: .search, preset: nil, overrides: [:])
                && !Shortcuts.free(Keymap.Keys(key: "n", modifiers: .command), for: .search, preset: nil, overrides: [:])
                && Shortcuts.free(Keymap.Keys(key: "n", modifiers: .command), for: .search, preset: nil, overrides: [.newAgent: Keymap.Keys(key: "t", modifiers: .command)])
                && Shortcuts.keys(.palette, preset: .zed, overrides: [:]) == Keymap.Keys(key: "p", modifiers: .command)
                && Shortcuts.reconciled([.search: Keymap.Keys(key: "p", modifiers: .command)], preset: .vscode).isEmpty
                // Search drops (VS Code's palette is ⌘P), so it's ⌘⇧F again, which Review had taken: Review drops too.
                && Shortcuts.reconciled([.search: Keymap.Keys(key: "p", modifiers: .command), .review: Keymap.Keys(key: "f", modifiers: [.command, .shift])],
                                        preset: .vscode).isEmpty,
            "fuzzy": Fuzzy.score("main", "Sources/Main.swift")! > Fuzzy.score("main", "Sources/ermaxinon.swift") ?? 0
                && Fuzzy.score("zz", "MainWindow") == nil && Fuzzy.score("", "x") != nil,
            "notebookRoundTrip": MainActor.assumeIsolated { notebook() },
            "markdown": MarkdownView.blocks("# A\n\nOne\ntwo\n\n- x\n2. y\n```\ncode\n```") == [.heading(1, "A"), .paragraph("One two"), .item("•", "x"), .item("2.", "y"), .code("code")],
            "markdownBreaks": MarkdownView.blocks("Changed:\nfoo.swift", breaks: true) == [.paragraph("Changed:\nfoo.swift")],
            "changedLines": FileDoc.changedLines(from: "a\nb\nc", to: "a\nB\nc\nd") == [1, 3],
            "diffLines": DiffPane.parse(["@@ -3,2 +3,2 @@ f", " a", "-b", "+c"]).map { "\($0.sign)\($0.number)" } == ["@0", " 3", "-4", "+4"],
        ]
        let ok = checks.values.allSatisfy { $0 }
        let json = try! JSONSerialization.data(withJSONObject: ["ok": ok, "checks": checks], options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(ok ? 0 : 1)
    }

    /// A notebook as Jupyter writes it comes back byte for byte after a parse and a save.
    @MainActor private static func notebook() -> Bool {
        let jupyter = "{\n \"cells\": [\n  {\n   \"cell_type\": \"markdown\",\n   \"metadata\": {},\n   \"source\": [\n    \"# Export latency\\n\",\n    \"Median ms\"\n   ]\n  },\n  {\n   \"cell_type\": \"code\",\n   \"execution_count\": 1,\n   \"metadata\": {\n    \"B\": 0.1,\n    \"a\": 1.0,\n    \"b\": 1e-07,\n    \"tags\": [],\n    \"é\": \"café \\u0001\"\n   },\n   \"outputs\": [\n    {\n     \"name\": \"stdout\",\n     \"output_type\": \"stream\",\n     \"text\": [\n      \"100 412\\n\"\n     ]\n    }\n   ],\n   \"source\": [\n    \"import pandas as pd\\n\",\n    \"df = pd.read_csv(\\\"bench/exports.csv\\\")  # a/b : c\"\n   ]\n  }\n ],\n \"metadata\": {\n  \"kernelspec\": {\n   \"display_name\": \"Python 3\",\n   \"language\": \"python\",\n   \"name\": \"python3\"\n  }\n },\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n"
        guard let obj = try? JSONSerialization.jsonObject(with: Data(jupyter.utf8)) else { return false }
        return NotebookView.serialize(obj) == jupyter && NotebookView.lines("a\nb\n") == ["a\n", "b\n"] && NotebookView.lines("a\nb") == ["a\n", "b"]
    }

    /// Draws "W" in red at (0,0) with the cursor at (1,0), offscreen, and checks the pixels.
    @MainActor private static func renders() -> Bool {
        guard let r = Renderer(scale: 2, appearance: NSAppearance(named: .darkAqua)!) else { return false }
        // Screen frame: 2×1, cursor (1,0) visible, one line: "W" fg indexed 1 (red), then a blank.
        var p = Data([2, 0, 1, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 0])
        p += Data([0x57, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0]) + Data(repeating: 0, count: 12)
        var grid = Grid()
        guard grid.apply(p) else { return false }
        let (w, h) = (Int(r.cellSize.x) * 2, Int(r.cellSize.y))
        let px = r.snapshot(grid, width: w, height: h, padding: 0)
        let red = r.palette.slots[1], cursor = r.palette.cursor
        func at(_ x: Int, _ y: Int) -> SIMD4<UInt8> { let i = (y * w + x) * 4; return SIMD4(px[i + 2], px[i + 1], px[i], 255) }
        let glyphHasRed = (0..<h).contains { y in (0..<w / 2).contains { at($0, y) == red } }
        let cursorFilled = at(w * 3 / 4, h / 2) == cursor
        return px.count == w * h * 4 && glyphHasRed && cursorFilled
    }
}
