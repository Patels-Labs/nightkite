// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Nightkite was called Loom until December 2026. The first time it runs where Loom did, it takes over Loom's settings
/// and its folder of sessions. Nothing is deleted: agents still running report to the folder they were started with, so
/// its old name stays as a link to the new one, and Loom's core hands them over as it does in an update.
enum Moved {
    private static let key = "movedFromLoom"

    /// Before anything reads a setting or looks for the core.
    static func run() {
        // A stand-in home (LOOM_HOME) has a folder of its own to move, but your settings wait for a real run; and a
        // real run isn't the bench, nor a snapshot.
        let yours = Daemon.home == FileManager.default.homeDirectoryForCurrentUser
        guard !Bench.latencyRequested, !(yours && Snapshot.path != nil) else { return }
        folder(in: Daemon.home.appending(path: "Library/Application Support"))
        guard yours, !UserDefaults.standard.bool(forKey: key) else { return }
        let old = UserDefaults.standard.persistentDomain(forName: "com.heetpatel.loom") ?? [:]
        let mine = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        for (k, v) in settings(old) where mine[k] == nil { UserDefaults.standard.set(v, forKey: k) }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Loom's settings under their new names: the icon and shortcut choices were stored by the app's name, and the open
    /// tabs by the folder's path.
    static func settings(_ old: [String: Any]) -> [String: Any] {
        Dictionary(old.map { k, v in
            let k = k.hasPrefix("workspace:") ? k.replacingOccurrences(of: "/Application Support/Loom/", with: "/Application Support/Nightkite/") : k
            return switch v as? String {
            case "Loom": (k, Keymap.nightkite.rawValue)
            case "LoomPreview": (k, AppIcon.preview.rawValue)
            case "LoomDev": (k, AppIcon.dev.rawValue)
            default: (k, v)
            }
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Renames Loom's folder, unless there's nothing to move or Nightkite has its own already (a core that only
    /// started there and kept nothing doesn't count). It's moved and linked, or left as it was.
    static func folder(in support: URL) {
        let fm = FileManager.default
        let old = support.appending(path: "Loom"), new = support.appending(path: "Nightkite")
        let kind = (try? fm.attributesOfItem(atPath: old.path))?[.type] as? FileAttributeType  // a link isn't followed
        guard kind == .typeDirectory else { return }
        func say(_ text: String) { FileHandle.standardError.write(Data("Nightkite: \(text)\n".utf8)) }
        do {
            if let there = try? fm.contentsOfDirectory(atPath: new.path) {
                guard there.allSatisfy({ $0.hasSuffix(".lock") || $0.hasSuffix(".sock") }) else { return say("Loom's folder stays: Nightkite has sessions of its own") }
                try fm.removeItem(at: new)
            }
            try fm.moveItem(at: old, to: new)
            do { try fm.createSymbolicLink(atPath: old.path, withDestinationPath: "Nightkite") } catch {
                try fm.moveItem(at: new, to: old)
                throw error
            }
        } catch { say("couldn't move Loom's folder: \(error)") }
    }

    /// Whether a running core is the one inside Loom.app.
    static func isLooms(pid: Int32) -> Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path).hasSuffix("/Loom.app/Contents/Helpers/loomd")
    }

    /// For `--self-test`: moves a stand-in once, leaves it alone after, and never over a folder that's there.
    static func works() -> Bool {
        let fm = FileManager.default, base = fm.temporaryDirectory.appending(path: "nightkite-moved-\(getpid())")
        defer { try? fm.removeItem(at: base) }
        func text(_ p: String) -> String? { try? String(contentsOf: base.appending(path: p), encoding: .utf8) }
        do {
            try fm.createDirectory(at: base.appending(path: "Loom"), withIntermediateDirectories: true)
            try "yours".write(to: base.appending(path: "Loom/loomd.json"), atomically: true, encoding: .utf8)
            // A core that started in the new place and kept nothing isn't in the way.
            try fm.createDirectory(at: base.appending(path: "Nightkite"), withIntermediateDirectories: true)
            try "".write(to: base.appending(path: "Nightkite/loomd.lock"), atomically: true, encoding: .utf8)
            folder(in: base)
            folder(in: base)
            guard text("Nightkite/loomd.json") == "yours", text("Loom/loomd.json") == "yours" else { return false }
            try fm.removeItem(at: base.appending(path: "Loom"))
            try fm.createDirectory(at: base.appending(path: "Loom"), withIntermediateDirectories: true)
            folder(in: base)
            return text("Nightkite/loomd.json") == "yours" && text("Loom/loomd.json") == nil
                && settings(["keymap": "Loom", "n": 3])["keymap"] as? String == "Nightkite"
                && settings(["workspace:/u/Library/Application Support/Loom/loomd.sock": 1]).keys.first == "workspace:/u/Library/Application Support/Nightkite/loomd.sock"
        } catch { return false }
    }
}
