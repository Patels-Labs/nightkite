// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A commit (core/night-proto `Commit`). `at`: when it was committed, in Unix seconds.
public struct Commit: Decodable, Sendable, Equatable, Identifiable {
    public let hash: String
    public let parents: [String]
    public let subject: String
    public let author: String
    public let at: UInt64
    /// The branches and tags that point at it.
    public let refs: [GitRef]
    public var id: String { hash }
    public var short: String { String(hash.prefix(7)) }

    public init(hash: String, parents: [String] = [], subject: String = "", author: String = "", at: UInt64 = 0, refs: [GitRef] = []) {
        (self.hash, self.parents, self.subject, self.author, self.at, self.refs) = (hash, parents, subject, author, at, refs)
    }

    private enum K: String, CodingKey { case hash, parents, subject, author, at, refs }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        hash = try c.decode(String.self, forKey: .hash)
        parents = try c.decode([String].self, forKey: .parents)
        subject = try c.decode(String.self, forKey: .subject)
        author = try c.decode(String.self, forKey: .author)
        at = try c.decode(UInt64.self, forKey: .at)
        refs = try c.decodeIfPresent([GitRef].self, forKey: .refs) ?? []
    }
}

/// A branch or tag. `head`: it's checked out (or it's "HEAD" itself, when no branch is).
public struct GitRef: Decodable, Sendable, Equatable, Hashable {
    public enum Kind: String, Decodable, Sendable { case branch, remote, tag }
    public let name: String
    public let kind: Kind
    public let head: Bool

    public init(name: String, kind: Kind, head: Bool = false) { (self.name, self.kind, self.head) = (name, kind, head) }

    private enum K: String, CodingKey { case name, kind, head }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(Kind.self, forKey: .kind)
        head = try c.decodeIfPresent(Bool.self, forKey: .head) ?? false
    }
}

/// A file a commit changed, by its path in the repository. `old`: its path before, when the commit moved it.
/// `added`/`removed`: lines; nil for a binary file.
public struct ChangedFile: Decodable, Sendable, Equatable, Hashable {
    public let path: String
    public let old: String?
    public let added: Int?
    public let removed: Int?

    public init(path: String, old: String? = nil, added: Int? = nil, removed: Int? = nil) {
        (self.path, self.old, self.added, self.removed) = (path, old, added, removed)
    }
}

/// Commits laid out as a graph: a lane for each, and the lines from each to its parents. The main branch keeps the
/// first lane; every other line of work takes the first one free, and gives it back where it ends.
public struct CommitGraph: Sendable, Equatable {
    /// A line from a commit to one of its parents, by row. It leaves lane `from`, runs down `run` and arrives in `to`.
    /// `parent` nil: it's older than the list, so the line runs off the end.
    public struct Edge: Sendable, Equatable {
        public let child: Int
        public let parent: Int?
        public let from: Int
        public let run: Int
        public let to: Int
        /// To a merge's second parent (or a later one): what it brought in.
        public let merged: Bool
    }

    public let commits: [Commit]
    public let lanes: [Int]
    public let edges: [Edge]
    /// The edges that cross or touch each row.
    public let crossing: [[Int]]
    /// How many lanes it uses.
    public let width: Int
    private let rows: [String: Int]

    /// `commits`: children before their parents.
    public init(_ commits: [Commit]) {
        self.commits = commits
        let rows = Dictionary(commits.enumerated().map { ($1.hash, $0) }, uniquingKeysWith: { a, _ in a })
        // What each lane is waiting for. The main branch's tip waits in the first from the start, so nothing takes it.
        var waiting: [String?] = Self.trunk(commits).map { [$0.hash] } ?? []
        var lanes: [Int] = [], width = 0
        var drafts: [(child: Int, parent: String, run: Int, merged: Bool)] = []
        func free() -> Int {
            if let i = waiting.firstIndex(of: nil) { return i }
            waiting.append(nil)
            return waiting.count - 1
        }
        for (row, c) in commits.enumerated() {
            let lane = waiting.firstIndex(of: c.hash) ?? free()
            for i in waiting.indices where waiting[i] == c.hash { waiting[i] = nil }
            lanes.append(lane)
            for (k, p) in c.parents.enumerated() {
                let run = k == 0 ? lane : waiting.firstIndex(of: p) ?? free()
                waiting[run] = p
                drafts.append((row, p, run, k > 0))
            }
            width = max(width, waiting.count)
        }
        let edges = drafts.map { d in
            let parent = rows[d.parent]
            return Edge(child: d.child, parent: parent, from: lanes[d.child], run: d.run, to: parent.map { lanes[$0] } ?? d.run, merged: d.merged)
        }
        var crossing = [[Int]](repeating: [], count: commits.count)
        for (i, e) in edges.enumerated() {
            for row in e.child...max(e.child, e.parent ?? commits.count - 1) { crossing[row].append(i) }
        }
        (self.rows, self.lanes, self.edges, self.crossing, self.width) = (rows, lanes, edges, crossing, width)
    }

    public func row(of hash: String) -> Int? { rows[hash] }

    /// The checked-out commit's row.
    public var head: Int? { commits.firstIndex { $0.refs.contains(where: \.head) } }

    /// The newest of `main` or `master`, here or on a remote; else what's checked out.
    private static func trunk(_ commits: [Commit]) -> Commit? {
        commits.first { $0.refs.contains { r in
            ["main", "master"].contains(r.kind == .remote ? r.name.split(separator: "/", maxSplits: 1).last.map(String.init) ?? "" : r.kind == .branch ? r.name : "")
        } } ?? commits.first { $0.refs.contains(where: \.head) }
    }

    /// What a merge brought in: the rows its other parents reach and its first doesn't. `whole`: false if some are older
    /// than the list. Nothing for a commit that isn't a merge.
    public func brought(by row: Int) -> (rows: Set<Int>, whole: Bool) {
        guard commits[row].parents.count > 1 else { return ([], true) }
        func reach(_ from: [String]) -> Set<String> {
            var seen: Set<String> = [], next = from
            while let h = next.popLast() {
                if seen.insert(h).inserted, let r = rows[h] { next += commits[r].parents }
            }
            return seen
        }
        let hashes = reach(Array(commits[row].parents.dropFirst())).subtracting(reach([commits[row].parents[0]]))
        let found = hashes.compactMap { rows[$0] }
        return (Set(found), found.count == hashes.count)
    }
}
