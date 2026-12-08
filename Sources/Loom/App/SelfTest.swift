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
            "fuzzy": Fuzzy.score("main", "Sources/Main.swift")! > Fuzzy.score("main", "Sources/ermaxinon.swift") ?? 0
                && Fuzzy.score("zz", "MainWindow") == nil && Fuzzy.score("", "x") != nil,
            "diffLines": DiffPane.parse(["@@ -3,2 +3,2 @@ f", " a", "-b", "+c"]).map { "\($0.sign)\($0.number)" } == ["@0", " 3", "-4", "+4"],
        ]
        let ok = checks.values.allSatisfy { $0 }
        let json = try! JSONSerialization.data(withJSONObject: ["ok": ok, "checks": checks], options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(ok ? 0 : 1)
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
