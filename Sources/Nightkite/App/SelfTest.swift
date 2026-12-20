// SPDX-License-Identifier: Apache-2.0
import AppKit
import Shuttle

/// `Nightkite --self-test`: checks the built app without opening a window, prints JSON, exits 0 or 1.
/// Run by ./build.sh on every build, the way Glint's CI ran Glint --self-test.
enum SelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--self-test") else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let checks: [String: Bool] = [
            "bundleID": Bundle.main.bundleIdentifier == "com.heetpatel.nightkite",
            "version": info["CFBundleShortVersionString"] is String,
            "icon": ["Nightkite", "NightkiteDev", "NightkitePreview"].contains(info["CFBundleIconName"] as? String ?? ""),
            "iconPreviews": MainActor.assumeIsolated { AppIcon.allCases.allSatisfy(showsKite) },
            "helper": FileManager.default.isExecutableFile(atPath: Bundle.main.bundleURL.appending(path: "Contents/Helpers/nightd").path),
            "render": MainActor.assumeIsolated { renders() },
            "underline": MainActor.assumeIsolated { underlines() },
            "emoji": MainActor.assumeIsolated { emoji() },
            "keys": MainActor.assumeIsolated { keys() },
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
            "terminalSpeech": TerminalView.fresh(old: ["$ ls", "✻ Thinking… (2s)"], new: ["$ ls", "a.txt", "✻ Thinking… (3s)", "$ ec"], cursor: 3) == ["a.txt"]
                && TerminalView.fresh(old: ["Step 2/5", "---"], new: ["Step 3/5", "---", "42"], cursor: 9) == ["Step 3/5", "42"]
                && TerminalView.starts(["ab", "", "c"]) == [0, 3, 4],
            "changedLines": FileDoc.changedLines(from: "a\nb\nc", to: "a\nB\nc\nd") == [1, 3],
        ]
        let ok = checks.values.allSatisfy { $0 }
        let json = try! JSONSerialization.data(withJSONObject: ["ok": ok, "checks": checks], options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(ok ? 0 : 1)
    }

    /// Each icon's picture has the kite's orange where the kite is: a conversion in the build once scrambled them.
    @MainActor private static func showsKite(_ icon: AppIcon) -> Bool {
        guard let rep = icon.image?.representations.first as? NSBitmapImageRep else { return false }
        func at(_ x: Double, _ y: Double) -> NSColor? {  // of the icon's 1024 canvas, which is 824 of the picture's
            rep.colorAt(x: Int((100 + x * 824 / 1024) / 1024 * Double(rep.pixelsWide)), y: Int((100 + y * 824 / 1024) / 1024 * Double(rep.pixelsHigh)))?.usingColorSpace(.sRGB)
        }
        return [(500.0, 400.0), (520, 480)].allSatisfy { p in
            guard let c = at(p.0, p.1) else { return false }
            return c.redComponent > 0.75 && (0.2...0.75).contains(c.greenComponent) && c.blueComponent < 0.45
        }
    }

    /// A notebook as Jupyter writes it comes back byte for byte after a parse and a save.
    @MainActor private static func notebook() -> Bool {
        let jupyter = "{\n \"cells\": [\n  {\n   \"cell_type\": \"markdown\",\n   \"metadata\": {},\n   \"source\": [\n    \"# Export latency\\n\",\n    \"Median ms\"\n   ]\n  },\n  {\n   \"cell_type\": \"code\",\n   \"execution_count\": 1,\n   \"metadata\": {\n    \"B\": 0.1,\n    \"a\": 1.0,\n    \"b\": 1e-07,\n    \"tags\": [],\n    \"é\": \"café \\u0001\"\n   },\n   \"outputs\": [\n    {\n     \"name\": \"stdout\",\n     \"output_type\": \"stream\",\n     \"text\": [\n      \"100 412\\n\"\n     ]\n    }\n   ],\n   \"source\": [\n    \"import pandas as pd\\n\",\n    \"df = pd.read_csv(\\\"bench/exports.csv\\\")  # a/b : c\"\n   ]\n  }\n ],\n \"metadata\": {\n  \"kernelspec\": {\n   \"display_name\": \"Python 3\",\n   \"language\": \"python\",\n   \"name\": \"python3\"\n  }\n },\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n"
        guard let obj = try? JSONSerialization.jsonObject(with: Data(jupyter.utf8)) else { return false }
        return NotebookView.serialize(obj) == jupyter && NotebookView.lines("a\nb\n") == ["a\n", "b\n"] && NotebookView.lines("a\nb") == ["a\n", "b"]
    }

    /// Terminal keys as xterm sends them: normal and application cursor mode (DECCKM), modifiers, function keys.
    @MainActor private static func keys() -> Bool {
        func key(_ code: Int, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], _ modes: Grid.Modes = []) -> String? {
            let ch = String(Character(Unicode.Scalar(UInt32(code))!))
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                           characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: keyCode),
                  let d = TerminalView.bytes(for: e, modes: modes) else { return nil }
            return String(decoding: d, as: UTF8.self)
        }
        let up = NSUpArrowFunctionKey
        return key(up, 126) == "\u{1b}[A"
            && key(up, 126, [], .appCursor) == "\u{1b}OA"
            && key(NSRightArrowFunctionKey, 124, .control) == "\u{1b}[1;5C"
            && key(NSRightArrowFunctionKey, 124, .control, .appCursor) == "\u{1b}[1;5C"   // modifiers win over app mode
            && key(NSF5FunctionKey, 96) == "\u{1b}[15~"
            && key(NSF1FunctionKey, 122) == "\u{1b}OP"
            && key(NSBackTabCharacter, 48, .shift) == "\u{1b}[Z"
            && key(NSLeftArrowFunctionKey, 123, .option) == "\u{1b}b"
            && key(NSF12FunctionKey, 111, .shift) == "\u{1b}[24;2~"
            // The wheel: history in a shell, arrows in a full-screen program, wheel events to one that wants the mouse.
            && TerminalView.wheel(3, at: (0, 0), modes: []) == nil
            && TerminalView.wheel(2, at: (0, 0), modes: .altScreen) == Data("\u{1b}[A\u{1b}[A".utf8)
            && TerminalView.wheel(-1, at: (0, 0), modes: [.altScreen, .appCursor]) == Data("\u{1b}OB".utf8)
            && TerminalView.wheel(1, at: (4, 2), modes: [.mouse, .sgrMouse]) == Data("\u{1b}[<64;5;3M".utf8)
            && TerminalView.wheel(-1, at: (4, 2), modes: .mouse) == Data([0x1b, 0x5b, 0x4d, 97, 37, 35])
    }

    /// An underlined red "W": the underline puts red below the baseline, where the glyph itself never reaches.
    @MainActor private static func underlines() -> Bool {
        guard let r = Renderer(scale: 2, appearance: NSAppearance(named: .darkAqua)!) else { return false }
        // 1×1, cursor hidden: "W", fg indexed 1 (red), flags fgIndexed | underline.
        var p = Data([1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0])
        p += Data([0x57, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0x41, 0])
        var grid = Grid()
        guard grid.apply(p) else { return false }
        let (w, h) = (Int(r.cellSize.x), Int(r.cellSize.y))
        let px = r.snapshot(grid, width: w, height: h, padding: 0)
        let red = r.palette.slots[1]
        func at(_ x: Int, _ y: Int) -> SIMD4<UInt8> { let i = (y * w + x) * 4; return SIMD4(px[i + 2], px[i + 1], px[i], 255) }
        return (h * 3 / 4..<h).contains { y in at(w / 2, y) == red }
    }

    /// "😀" in its own colours: a warm yellow pixel, which no foreground colour here would draw.
    @MainActor private static func emoji() -> Bool {
        guard let r = Renderer(scale: 2, appearance: NSAppearance(named: .darkAqua)!) else { return false }
        // 2×1, cursor hidden: U+1F600, wide, then its spacer.
        var p = Data([2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0])
        p += Data([0x00, 0xF6, 0x01, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x08]) + Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x10])
        var grid = Grid()
        guard grid.apply(p) else { return false }
        let (w, h) = (Int(r.cellSize.x) * 2, Int(r.cellSize.y))
        let px = r.snapshot(grid, width: w, height: h, padding: 0)
        return stride(from: 0, to: px.count, by: 4).contains { i in
            let (b, g, red) = (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
            return red > 180 && g > 120 && b < 90
        }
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
