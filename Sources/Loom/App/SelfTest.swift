import Foundation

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
        ]
        let ok = checks.values.allSatisfy { $0 }
        let json = try! JSONSerialization.data(withJSONObject: ["ok": ok, "checks": checks], options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(ok ? 0 : 1)
    }
}
