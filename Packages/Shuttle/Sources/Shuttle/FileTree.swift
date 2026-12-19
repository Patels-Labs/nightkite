// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A flat, `/`-separated listing as a tree: folders first, then files, in Finder's order.
/// ponytail: rebuilt per listing (sorting ~8k entries, a few ms); keep one per listing if it shows in profiles.
public struct FileTree: Sendable {
    public struct Row: Sendable {
        public let entry: FileEntry
        public let name: String
        public let depth: Int
    }

    public let entries: [FileEntry]
    private let children: [String: [(name: String, entry: FileEntry)]]

    public init(_ entries: [FileEntry]) {
        self.entries = entries
        var children: [String: [(name: String, entry: FileEntry)]] = [:]
        for e in entries { children[Self.parent(of: e.path), default: []].append((Self.name(of: e.path), e)) }
        for key in children.keys {
            children[key]!.sort { a, b in
                a.entry.dir != b.entry.dir ? a.entry.dir : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        self.children = children
    }

    /// The rows to show: everything under the root, descending only into `expanded` folders.
    public func rows(expanded: Set<String>) -> [Row] {
        var rows: [Row] = []
        func visit(_ dir: String, _ depth: Int) {
            for (name, e) in children[dir] ?? [] {
                rows.append(Row(entry: e, name: name, depth: depth))
                if e.dir, expanded.contains(e.path) { visit(e.path, depth + 1) }
            }
        }
        visit("", 0)
        return rows
    }

    public static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    public static func name(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
    }

    /// "a/b/c.txt" → ["a", "a/b"].
    public static func ancestors(of path: String) -> [String] {
        var out: [String] = []
        var p = parent(of: path)
        while !p.isEmpty { out.append(p); p = parent(of: p) }
        return out
    }

    public static func statusName(_ s: String) -> String {
        switch s {
        case "M": "modified"
        case "A": "added"
        case "D": "deleted"
        case "U": "untracked"
        case "C": "conflict"
        default: s
        }
    }
}
