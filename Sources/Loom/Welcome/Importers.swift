import AppKit
import Foundation
import SQLite3

/// Projects you've had open in other editors, read from their own records, for the welcome to bring into Loom.
/// Reads only those records: a project's folder is never touched until you pick it (some sit in folders macOS
/// asks permission for, like Downloads).
struct EditorProjects: Identifiable, Sendable {
    let id: String          // the editor's name
    let bundleID: String?   // for its icon
    let folders: [String]   // newest first, absolute
}

enum Importers {
    /// Every editor found with at least one recent folder, in a fixed order (VS Code's family, Zed, JetBrains).
    /// Zed's query needs its current schema (`remote_connection_id`); an older one just finds nothing.
    static func scan() -> [EditorProjects] {
        let support = URL.homeDirectory.appending(path: "Library/Application Support")
        var found: [EditorProjects] = []

        // VS Code and its forks keep the same records.
        let family: [(String, String, String)] = [
            ("VS Code", "Code", "com.microsoft.VSCode"),
            ("VS Code Insiders", "Code - Insiders", "com.microsoft.VSCodeInsiders"),
            ("Cursor", "Cursor", "com.todesktop.230313mzl4w4u92"),
            ("Windsurf", "Windsurf", "com.exafunction.windsurf"),
            ("VSCodium", "VSCodium", "com.vscodium"),
        ]
        for (name, dir, bundle) in family {
            let storage = support.appending(path: "\(dir)/User/globalStorage")
            var folders = (try? Data(contentsOf: storage.appending(path: "storage.json"))).map(vscodeMenu) ?? []
            if folders.isEmpty, let json = sqliteValue(storage.appending(path: "state.vscdb").path,
                                                        "SELECT value FROM ItemTable WHERE key = 'history.recentlyOpenedPathsList'") {
                folders = vscodeHistory(json)
            }
            if !folders.isEmpty { found.append(EditorProjects(id: name, bundleID: bundle, folders: folders)) }
        }

        let zed = support.appending(path: "Zed/db/0-stable/db.sqlite").path
        let zedFolders = sqliteColumn(zed, "SELECT paths FROM workspaces WHERE remote_connection_id IS NULL AND paths != '' ORDER BY timestamp DESC")
            .flatMap { $0.split(separator: "\n").map(String.init) }
        if !zedFolders.isEmpty { found.append(EditorProjects(id: "Zed", bundleID: "dev.zed.Zed", folders: unique(zedFolders))) }

        // JetBrains: one folder per product and version; the newest of each product that has projects.
        let products: [(String, String, String)] = [
            ("IntelliJIdea", "IntelliJ IDEA", "com.jetbrains.intellij"), ("IdeaIC", "IntelliJ IDEA CE", "com.jetbrains.intellij.ce"),
            ("PyCharm", "PyCharm", "com.jetbrains.pycharm"), ("WebStorm", "WebStorm", "com.jetbrains.WebStorm"),
            ("GoLand", "GoLand", "com.jetbrains.goland"), ("CLion", "CLion", "com.jetbrains.CLion"),
            ("Rider", "Rider", "com.jetbrains.rider"), ("RustRover", "RustRover", "com.jetbrains.rustrover"),
            ("PhpStorm", "PhpStorm", "com.jetbrains.PhpStorm"), ("RubyMine", "RubyMine", "com.jetbrains.rubymine"),
            ("DataGrip", "DataGrip", "com.jetbrains.datagrip"),
        ]
        let jb = support.appending(path: "JetBrains")
        let dirs = ((try? FileManager.default.contentsOfDirectory(atPath: jb.path)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for (prefix, name, bundle) in products {
            // "PyCharm2025.2", not "PyCharmCE2025.2" under "PyCharm": the rest must start with the version.
            for dir in dirs where dir.hasPrefix(prefix) && dir.dropFirst(prefix.count).first?.isNumber == true {
                let xml = jb.appending(path: "\(dir)/options/recentProjects.xml")
                if let data = try? Data(contentsOf: xml) {
                    let folders = jetbrains(data, home: NSHomeDirectory())
                    if !folders.isEmpty { found.append(EditorProjects(id: name, bundleID: bundle, folders: folders)); break }
                }
            }
        }
        return found
    }

    // MARK: Parsers (pure, checked by --self-test)

    /// VS Code's `storage.json`: its File ▸ Open Recent menu as last drawn, newest first.
    // An app bundle opened as a folder is not a project.
    static func vscodeMenu(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let menus = (root["lastKnownMenubarData"] as? [String: Any])?["menus"] as? [String: Any],
              let file = (menus["File"] as? [String: Any])?["items"] as? [[String: Any]] else { return [] }
        let recent = file.compactMap { ($0["submenu"] as? [String: Any])?["items"] as? [[String: Any]] }.flatMap { $0 }
        return unique(recent.compactMap { item in
            guard item["id"] as? String == "openRecentFolder", let uri = item["uri"] as? [String: Any],
                  uri["scheme"] as? String == "file" else { return nil }
            return uri["path"] as? String
        })
    }

    /// The older record, in `state.vscdb`: `{"entries":[{"folderUri":"file:///…"}, …]}`, newest first.
    static func vscodeHistory(_ json: String) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else { return [] }
        return unique(entries.compactMap { ($0["folderUri"] as? String).flatMap(URL.init(string:)) }.filter(\.isFileURL).map(\.path))
    }

    /// JetBrains' `recentProjects.xml`: an `entry` per project, its key the path (`$USER_HOME$` for home),
    /// newest activation first.
    static func jetbrains(_ data: Data, home: String) -> [String] {
        final class Reader: NSObject, XMLParserDelegate {
            var projects: [(path: String, when: Double)] = []
            var inInfo = false
            func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
                if name == "option", a["name"] == "additionalInfo" { inInfo = true }
                if inInfo, name == "entry", let key = a["key"] { projects.append((key, 0)) }
                if inInfo, name == "option", a["name"] == "activationTimestamp" || (a["name"] == "projectOpenTimestamp" && projects.last?.when == 0),
                   let v = a["value"].flatMap(Double.init), !projects.isEmpty {
                    projects[projects.count - 1].when = v
                }
            }
            func parser(_ p: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                if name == "map" { inInfo = false }
            }
        }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        let sorted = reader.projects.enumerated().sorted { ($0.element.when, -$0.offset) > ($1.element.when, -$1.offset) }
        return unique(sorted.map { $0.element.path.replacingOccurrences(of: "$USER_HOME$", with: home) }.filter { $0.hasPrefix("/") })
    }

    /// Folders macOS asks about before an app reads them (Desktop, Documents, Downloads, iCloud Drive, other cloud
    /// drives) or that may be slow or gone (other volumes): never picked for you.
    static func asks(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        return path.hasPrefix("/Volumes/")
            || ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"]
                .contains { path == "\(home)/\($0)" || path.hasPrefix("\(home)/\($0)/") }
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { !$0.hasSuffix(".app") && seen.insert($0).inserted }
    }

    // MARK: SQLite, read-only

    private static func sqliteColumn(_ path: String, _ sql: String) -> [String] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 500)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
            else if let b = sqlite3_column_blob(stmt, 0) {
                out.append(String(decoding: Data(bytes: b, count: Int(sqlite3_column_bytes(stmt, 0))), as: UTF8.self))
            }
        }
        return out
    }

    private static func sqliteValue(_ path: String, _ sql: String) -> String? { sqliteColumn(path, sql).first }

    /// Checks the parsers on made-up records.
    static func selfTest() -> Bool {
        let menu = #"{"lastKnownMenubarData":{"menus":{"File":{"items":[{"id":"x"},{"label":"Open Recent","submenu":{"items":[{"id":"openRecentFolder","uri":{"path":"/a/one","scheme":"file"}},{"id":"openRecentFile","uri":{"path":"/a/f.txt","scheme":"file"}},{"id":"openRecentFolder","uri":{"path":"/b","scheme":"vscode-remote"}},{"id":"openRecentFolder","uri":{"path":"/a/two/","scheme":"file"}},{"id":"openRecentFolder","uri":{"path":"/a/one","scheme":"file"}}]}}]}}}}"#
        let history = #"{"entries":[{"folderUri":"file:///x/a%20b"},{"fileUri":"file:///x/f"},{"folderUri":"vscode-remote://ssh/x"},{"folderUri":"file:///x/c"}]}"#
        let xml = """
        <application><component name="RecentProjectsManager"><option name="additionalInfo"><map>
        <entry key="$USER_HOME$/old"><value><RecentProjectMetaInfo><option name="activationTimestamp" value="100" /></RecentProjectMetaInfo></value></entry>
        <entry key="/abs/new"><value><RecentProjectMetaInfo><option name="activationTimestamp" value="300" /></RecentProjectMetaInfo></value></entry>
        <entry key="$USER_HOME$/mid"><value><RecentProjectMetaInfo><option name="projectOpenTimestamp" value="200" /></RecentProjectMetaInfo></value></entry>
        </map></option><option name="lastOpenedProject" value="/not/this" /></component></application>
        """
        return vscodeMenu(Data(menu.utf8)) == ["/a/one", "/a/two"]
            && vscodeHistory(history) == ["/x/a b", "/x/c"]
            && jetbrains(Data(xml.utf8), home: "/Users/me") == ["/abs/new", "/Users/me/mid", "/Users/me/old"]
    }
}
