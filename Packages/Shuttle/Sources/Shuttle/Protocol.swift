import Foundation

/// Swift side of `core/loom-proto` (Rust). Kept by hand in step with it; ShuttleTests checks the bytes match.
public enum Wire {
    public static let protocolVersion: UInt32 = 2
    public static let maxFrame = 1 << 20
    public static let header = 9
    public static let cellBytes = 12
    public static let screenHeader = 12
    /// The daemon's `clamp_size` limits (core/loom-proto).
    public static let maxSide = 1000, maxCells = 80_000

    public enum Kind: UInt8, Sendable {
        case control = 0, input = 1, screen = 2
    }

    public static func frame(_ kind: Kind, channel: UInt32 = 0, _ payload: Data) -> Data {
        var out = Data(capacity: header + payload.count)
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(kind.rawValue)
        withUnsafeBytes(of: channel.littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    public struct Frame: Sendable {
        public let kind: UInt8
        public let channel: UInt32
        public let payload: Data
    }

    public enum DecodeError: Error, Equatable { case tooLarge(Int) }

    /// Takes one frame off the front of `buffer` if it is complete; rejects an oversized length first.
    public static func takeFrame(_ buffer: inout Data) throws(DecodeError) -> Frame? {
        guard buffer.count >= header else { return nil }
        let start = buffer.startIndex
        let len = Int(buffer.u32(at: start))
        guard len <= maxFrame else { throw .tooLarge(len) }
        guard buffer.count >= header + len else { return nil }
        let frame = Frame(kind: buffer[start + 4], channel: buffer.u32(at: start + 5),
                          payload: Data(buffer[(start + header)..<(start + header + len)]))
        buffer.removeSubrange(start..<(start + header + len))
        return frame
    }
}

// MARK: - Control messages (JSON, tagged by "type", camelCase like serde's output)

public enum ClientMsg: Sendable, Equatable {
    case hello
    case open(program: String?, args: [String] = [], cwd: String?, cols: UInt16, rows: UInt16)
    case attach(id: UInt32)
    case detach(id: UInt32)
    case resize(id: UInt32, cols: UInt16, rows: UInt16)
    case close(id: UInt32)

    var json: [String: Any] {
        switch self {
        case .hello: ["type": "hello", "version": Wire.protocolVersion]
        case let .open(program, args, cwd, cols, rows):
            ["type": "open", "program": program as Any? ?? NSNull(), "args": args, "cwd": cwd as Any? ?? NSNull(), "cols": cols, "rows": rows]
        case let .attach(id): ["type": "attach", "id": id]
        case let .detach(id): ["type": "detach", "id": id]
        case let .resize(id, cols, rows): ["type": "resize", "id": id, "cols": cols, "rows": rows]
        case let .close(id): ["type": "close", "id": id]
        }
    }

    public var frame: Data {
        let body = try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return Wire.frame(.control, body)
    }
}

public enum DaemonMsg: Sendable, Equatable {
    case hello(version: UInt32, pid: Int32)
    case opened(id: UInt32)
    case attached(id: UInt32)
    case exited(id: UInt32)
    case error(String)

    public init?(json data: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let type = o["type"] as? String else { return nil }
        let u32 = { (k: String) in (o[k] as? NSNumber).map { UInt32(truncating: $0) } }
        switch type {
        case "hello": guard let v = u32("version"), let pid = o["pid"] as? NSNumber else { return nil }
            self = .hello(version: v, pid: pid.int32Value)
        case "opened": guard let id = u32("id") else { return nil }; self = .opened(id: id)
        case "attached": guard let id = u32("id") else { return nil }; self = .attached(id: id)
        case "exited": guard let id = u32("id") else { return nil }; self = .exited(id: id)
        case "error": self = .error(o["message"] as? String ?? "unknown error")
        default: return nil
        }
    }
}

// MARK: - Screens

/// One terminal cell as sent: codepoint, fg, bg (RGB or a palette slot in byte 0), flags.
public struct Cell: Sendable, Equatable {
    public var ch: UInt32 = 32
    public var fg: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var bg: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var flags: UInt16 = 0
    public init() {}

    public static func == (a: Cell, b: Cell) -> Bool {
        a.ch == b.ch && a.flags == b.flags && a.fg == b.fg && a.bg == b.bg
    }

    public enum Flag {
        public static let fgIndexed: UInt16 = 1 << 0, fgRGB: UInt16 = 1 << 1
        public static let bgIndexed: UInt16 = 1 << 2, bgRGB: UInt16 = 1 << 3
        public static let bold: UInt16 = 1 << 4, italic: UInt16 = 1 << 5, underline: UInt16 = 1 << 6
        public static let inverse: UInt16 = 1 << 7, dim: UInt16 = 1 << 8, strikeout: UInt16 = 1 << 9
        public static let hidden: UInt16 = 1 << 10, wide: UInt16 = 1 << 11, wideSpacer: UInt16 = 1 << 12
    }
}

/// A terminal's visible grid, patched in place by screen frames.
public struct Grid: Sendable {
    public private(set) var cols = 0
    public private(set) var rows = 0
    public private(set) var cells: [Cell] = []
    public private(set) var cursor: (col: Int, row: Int) = (0, 0)
    public private(set) var cursorVisible = true

    public init() {}

    /// Applies one screen payload. Returns false if it was malformed, and then leaves the grid unchanged.
    /// Sizes are checked against the daemon's own limits (`clamp_size`), so a bad frame can't allocate billions of cells.
    @discardableResult
    public mutating func apply(_ p: Data) -> Bool {
        p.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard raw.count >= Wire.screenHeader else { return false }
            let u16 = { (at: Int) in Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
            let cols = u16(0), rows = u16(2), count = u16(10)
            guard (1...Wire.maxSide).contains(cols), (1...Wire.maxSide).contains(rows), cols * rows <= Wire.maxCells,
                  count <= rows else { return false }
            let lineLen = 2 + cols * Wire.cellBytes
            guard raw.count == Wire.screenHeader + count * lineLen,
                  (0..<count).allSatisfy({ u16(Wire.screenHeader + $0 * lineLen) < rows }) else { return false }

            if cols != self.cols || rows != self.rows {
                self.cols = cols; self.rows = rows
                cells = Array(repeating: Cell(), count: cols * rows)
            }
            cursor = (min(u16(4), cols - 1), min(u16(6), rows - 1))
            cursorVisible = raw[8] & 1 != 0
            for n in 0..<count {
                let at = Wire.screenHeader + n * lineLen
                let row = u16(at)
                for c in 0..<cols {
                    let o = at + 2 + c * Wire.cellBytes
                    var cell = Cell()
                    cell.ch = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    cell.fg = (raw[o + 4], raw[o + 5], raw[o + 6])
                    cell.bg = (raw[o + 7], raw[o + 8], raw[o + 9])
                    cell.flags = UInt16(u16(o + 10))
                    cells[row * cols + c] = cell
                }
            }
            return true
        }
    }

    /// Row text, for tests and accessibility.
    public func text(row: Int) -> String {
        guard row < rows else { return "" }
        return String(String.UnicodeScalarView(cells[(row * cols)..<((row + 1) * cols)].compactMap { Unicode.Scalar($0.ch) }))
    }
}

extension Data {
    func u32(at i: Index) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
