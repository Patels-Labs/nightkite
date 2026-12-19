// SPDX-License-Identifier: Apache-2.0
import AppKit
import Foundation

/// A file open in an editor tab: its text, what's on disk, and changes made there while it's open.
/// One per path, kept while its tab is open, so switching tabs keeps unsaved edits.
@MainActor @Observable final class FileDoc {
    let url: URL
    /// What the editor shows.
    var text = ""
    /// What's on disk as last read or written: `text` differs when you have unsaved edits.
    private(set) var saved = ""
    /// Newer text on disk, written by someone else while you had unsaved edits.
    private(set) var disk: String?
    /// 0-based lines that changed on disk since you looked (reloaded in place under you).
    private(set) var marked: Set<Int> = []
    /// Why it can't be edited here (too large, not text, gone).
    private(set) var problem: String?
    private(set) var loaded = false

    var dirty: Bool { loaded && problem == nil && text != saved }

    /// Over this, files open read-only elsewhere (the architecture's line view will take them).
    nonisolated static let maxBytes = 10 << 20

    @ObservationIgnored private var source: DispatchSourceFileSystemObject?
    /// A reload is already on its way; `replacing` says whether it must re-arm the watch too.
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var replacing = false

    private static var open: [URL: FileDoc] = [:]

    static func doc(_ url: URL) -> FileDoc {
        if let d = open[url] { return d }
        let d = FileDoc(url: url)
        open[url] = d
        return d
    }

    static func closed(_ url: URL) {
        open[url]?.source?.cancel()
        open[url] = nil
    }

    static func existing(_ url: URL) -> FileDoc? { open[url] }

    /// Docs of folders that left Nightkite: dropped (they'd otherwise ask to be saved at quit).
    static func keep(under roots: [String]) {
        for url in open.keys where !roots.contains(where: { url.path.hasPrefix($0 + "/") }) { closed(url) }
    }

    static var unsaved: [FileDoc] { open.values.filter(\.dirty) }

    private init(url: URL) {
        self.url = url
        reload(first: true)
        follow()
    }

    /// Reads the file off the main thread (a slow disk, or macOS asking for folder access, mustn't freeze the window),
    /// then applies it. First time, or with no unsaved edits, it replaces the text, marking the lines that changed.
    /// With unsaved edits, a different file on disk becomes `disk`, for you to resolve.
    private func reload(first: Bool = false) {
        generation += 1  // only the latest read applies: two quick writes mustn't land out of order
        let gen = generation, url = url
        Task.detached(priority: .userInitiated) {
            let result = Self.read(url)
            await MainActor.run { [weak self] in
                // Something wrote since this read started (a save, a resolve): its answer is stale.
                guard let self, self.generation == gen else { return }
                self.apply(result, first: first)
            }
        }
    }

    private func apply(_ result: Result<String, Unreadable>, first: Bool) {
        switch result {
        case let .failure(why):
            // Gone with nothing unsaved: say so. With unsaved edits, keep them; ⌘S puts the file back.
            if first || text == saved { problem = why.why }
        case let .success(t):
            let wasGone = problem != nil
            problem = nil
            if first || !loaded || wasGone {
                text = t; saved = t; loaded = true
            } else if t == saved {
                disk = nil
            } else if text == saved {
                marked = Self.changedLines(from: saved, to: t)
                text = t; saved = t; disk = nil
            } else {
                disk = t
            }
        }
    }

    /// Bumped by every read and every change of `saved` made here, so only the latest read applies.
    @ObservationIgnored private var generation = 0

    struct Unreadable: Error, Sendable { let why: String }

    nonisolated static func read(_ url: URL) -> Result<String, Unreadable> {
        // Size only: attributesOfItem also reads extended attributes, which is slow and can wait on a privacy prompt.
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .failure(Unreadable(why: "It isn’t there any more.")) }
        if size > maxBytes { return .failure(Unreadable(why: "It’s over 10 MB, too large to edit here.")) }
        guard let data = try? Data(contentsOf: url) else { return .failure(Unreadable(why: "Nightkite can’t read it.")) }
        if data.prefix(8000).contains(0) { return .failure(Unreadable(why: "It isn’t text.")) }
        guard let s = String(data: data, encoding: .utf8) else { return .failure(Unreadable(why: "It isn’t UTF-8 text.")) }
        return .success(s)
    }

    /// Watches the file: written in place, or replaced (most editors and agents write a new file and rename it).
    private func follow() {
        source?.cancel()
        source = nil
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            // Not there (deleted, or a replace still landing): look again shortly, while the tab is open.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, Self.open[self.url] === self, self.source == nil else { return }
                    self.follow()
                    if self.source != nil { self.reload() }
                }
            }
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        s.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.replacing = self.replacing || !s.data.isDisjoint(with: [.delete, .rename])
                guard !self.pending else { return }  // one reload per burst of events
                self.pending = true
                // A replace lands a moment after the old file goes.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(self.replacing ? 100 : 30)) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let replaced = self.replacing
                        self.pending = false
                        self.replacing = false
                        self.reload()
                        if replaced { self.follow() }
                    }
                }
            }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    struct Changed: LocalizedError {
        var errorDescription: String? { "It changed on disk. Keep yours or take theirs first." }
    }

    /// ⌘S. Atomic, so an agent reading it never sees half a file. Never over a newer write you haven't seen:
    /// that becomes `disk` (the banner) and the save stops.
    func save() throws {
        guard loaded, problem == nil else { return }
        if case let .success(now) = Self.read(url), now != saved {
            disk = now
            throw Changed()
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        generation += 1
        saved = text
        disk = nil
        marked = []
        follow()  // the atomic write replaced the file we watched
    }

    /// Keep Mine: your text stays; the next save overwrites theirs.
    func keepMine() {
        generation += 1
        if let d = disk { saved = d }
        disk = nil
    }

    /// Take Agent's: your unsaved edits go; their text loads.
    func takeTheirs() {
        guard let d = disk else { return }
        generation += 1
        marked = Self.changedLines(from: text, to: d)
        text = d; saved = d; disk = nil
    }

    func clearMarks() { marked = [] }

    /// The lines of `new` that aren't in `old` where they were (inserted or changed), 0-based.
    nonisolated static func changedLines(from old: String, to new: String) -> Set<Int> {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var out = Set<Int>()
        for change in b.difference(from: a) {
            if case let .insert(offset, _, _) = change { out.insert(offset) }
        }
        return out
    }

    /// Lines as a span: "line 4", "lines 12–15", "lines 3–40".
    nonisolated static func span(_ lines: Set<Int>) -> String {
        guard let lo = lines.min(), let hi = lines.max() else { return "" }
        return lo == hi ? "line \(lo + 1)" : "lines \(lo + 1)–\(hi + 1)"
    }
}
