// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Syntax spans from `nightd highlight`, one process for the whole app that keeps its grammars compiled. Requests run
/// one at a time off the main thread; a process that dies is started again on the next request.
/// ponytail: no watchdog, so a grammar that hangs stalls highlighting (only) until the app restarts.
final class Highlighter: @unchecked Sendable {
    static let shared = Highlighter()

    struct Span {
        let range: NSRange  // UTF-16, as NSString counts
        let kind: UInt8
    }

    /// Bigger files stay plain (the editor itself takes up to 10 MB).
    static let maxBytes = 2 << 20

    private let queue = DispatchQueue(label: "Nightkite.highlight", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var rev: UInt32 = 0
    /// Each editor's latest request: older ones still queued are skipped, so a slow parse can't build a backlog.
    /// ponytail: an entry per editor ever opened (an Int each), never removed.
    private let lock = NSLock()
    private var latest: [ObjectIdentifier: Int] = [:]
    private var asked = 0

    /// Spans for `text` in the language of file extension `ext`, delivered on the main thread; empty for a language
    /// Nightkite doesn't have, nil if it couldn't be highlighted. Not delivered at all if `from` asks again first.
    func spans(from: AnyObject, ext: String, text: String, done: @escaping @MainActor ([Span]?) -> Void) {
        let key = ObjectIdentifier(from)
        lock.lock(); asked += 1; let mine = asked; latest[key] = mine; lock.unlock()
        queue.async {
            self.lock.lock(); let current = self.latest[key] == mine; self.lock.unlock()
            guard current else { return }
            let spans = self.ask(ext: ext.lowercased(), text: text)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(spans) } }
        }
    }

    private func ask(ext: String, text: String) -> [Span]? {
        let body = Data(text.utf8), e = Data(ext.utf8)
        guard body.count <= Self.maxBytes, e.count < 64 else { return nil }
        guard let (input, output) = running() else { return nil }
        rev &+= 1
        var req = Data()
        req.append(le: rev)
        req.append(le: UInt16(e.count))
        req.append(e)
        req.append(le: UInt32(body.count))
        req.append(body)
        do {
            try input.write(contentsOf: req)
            let head = try read(output, 8)
            guard head.u32(0) == rev else { throw CocoaError(.fileReadCorruptFile) }
            let n = Int(head.u32(4))
            let raw = try read(output, n * 9)
            return (0..<n).map { i in
                let start = Int(raw.u32(i * 9)), end = Int(raw.u32(i * 9 + 4))
                return Span(range: NSRange(location: start, length: end - start), kind: raw[raw.startIndex + i * 9 + 8])
            }
        } catch {
            stop()
            return nil
        }
    }

    private func running() -> (FileHandle, FileHandle)? {
        if let process, process.isRunning, let input, let output { return (input, output) }
        stop()
        let p = Process()
        p.executableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/nightd")
        p.arguments = ["highlight"]
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // A highlighter that died mustn't take the app with it: a write to its pipe fails instead of signalling.
        _ = fcntl(i.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        (process, input, output) = (p, i.fileHandleForWriting, o.fileHandleForReading)
        return (i.fileHandleForWriting, o.fileHandleForReading)
    }

    private func stop() {
        process?.terminate()
        try? input?.close()
        (process, input, output) = (nil, nil, nil)
    }

    private func read(_ h: FileHandle, _ count: Int) throws -> Data {
        var out = Data(capacity: count)
        while out.count < count {
            guard let more = try h.read(upToCount: count - out.count), !more.isEmpty else { throw CocoaError(.fileReadUnknown) }
            out.append(more)
        }
        return out
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(le v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    func u32(_ at: Int) -> UInt32 {
        let i = startIndex + at
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
