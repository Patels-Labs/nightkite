// SPDX-License-Identifier: Apache-2.0
import AppKit
import Shuttle
import QuartzCore
import SwiftUI

/// A session's terminal (nil: the latency bench's `cat`). One view per session: it keeps the last screen after
/// the process ends, and reattaches when the session gets a new terminal or the daemon connection comes back.
struct TerminalPane: NSViewRepresentable {
    let session: String?
    var terminal: UInt32? = nil
    var connection = 0

    func makeNSView(context: Context) -> TerminalView { TerminalView(session: session) }

    func updateNSView(_ view: TerminalView, context: Context) {
        view.follow(terminal: terminal, connection: connection)
        view.takeFocusIfFree()
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: ()) { view.release() }
}

/// One daemon terminal drawn with Metal. Draws as soon as a screen frame arrives; keys go straight to the socket.
@MainActor
final class TerminalView: NSView {
    static let padding: CGFloat = 12          // spacing token
    let session: String?

    private let metal = CAMetalLayer()
    private var renderer: Renderer?
    private var grid = Grid()
    private(set) var id: UInt32?
    private var started = false
    private var sentSize: (cols: UInt16, rows: UInt16) = (0, 0)
    /// Set by `--bench-latency` to time the present of the next screen frame.
    var onPresent: (@Sendable (CFTimeInterval) -> Void)?
    /// When the frame being drawn was applied, for the bench.
    private(set) var lastFrameAt: CFTimeInterval = 0

    init(session: String?) {
        self.session = session
        super.init(frame: .zero)
        metal.pixelFormat = .bgra8Unorm
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.framebufferOnly = true
        metal.maximumDrawableCount = 2      // keystroke latency: don't queue three frames ahead
        metal.isOpaque = true
        metal.displaySyncEnabled = false     // the window server composites us anyway; don't wait a vsync first
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metal }
    override var wantsUpdateLayer: Bool { true }   // the layer is ours; AppKit must not paint over it
    override func updateLayer() { draw() }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func viewDidMoveToWindow() {
        guard window != nil else {
            release()  // closed or taken out: stop the stream; attach again if it comes back
            started = false
            return
        }
        released = false
        takeFocusIfFree()
        configure()
        guard !started else { return }
        started = true
        Task { await start() }
    }

    override func layout() { super.layout(); configure() }
    override func viewDidChangeBackingProperties() { configure() }

    override func viewDidChangeEffectiveAppearance() {
        renderer?.palette = Palette(effectiveAppearance)
        draw()
    }

    private func configure() {
        guard let window else { return }
        let scale = window.backingScaleFactor
        if let renderer { renderer.setScale(scale) } else {
            renderer = Renderer(scale: scale, appearance: effectiveAppearance)
            metal.device = renderer?.device
        }
        metal.contentsScale = scale
        metal.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        sendSize()
        draw()
    }

    private var size: (cols: UInt16, rows: UInt16) {
        renderer?.gridSize(pixels: metal.drawableSize, padding: Self.padding * metal.contentsScale) ?? (80, 24)
    }

    private func sendSize() {
        guard let id, size != sentSize else { return }
        sentSize = size
        Daemon.shared.resize(id, cols: sentSize.cols, rows: sentSize.rows)
    }

    private func draw(onPresented: (@Sendable (CFTimeInterval) -> Void)? = nil) {
        renderer?.draw(grid, in: metal, padding: Self.padding * metal.contentsScale, onPresented: onPresented)
    }

    // MARK: Session

    private var followed: (terminal: UInt32?, connection: Int) = (nil, 0)
    private var released = false

    /// The session's terminal or the connection changed: attach to what's there now.
    func follow(terminal: UInt32?, connection: Int) {
        guard session != nil, (terminal, connection) != followed else { return }
        let first = followed == (nil, 0)
        followed = (terminal, connection)
        if !first, started, terminal != nil { Task { await start() } }
    }

    /// Typing goes to the terminal unless something else (the search field) has the keyboard.
    func takeFocusIfFree() {
        guard let window, window.firstResponder === window || window.firstResponder == nil else { return }
        window.makeFirstResponder(self)
    }

    /// After an overlay closes: the key window's terminal takes the keyboard back, if nothing else has it.
    static func refocus() {
        guard let window = NSApp.keyWindow else { return }
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        func find(_ v: NSView) -> TerminalView? { (v as? TerminalView) ?? v.subviews.lazy.compactMap(find).first }
        if let root = window.contentView { find(root)?.takeFocusIfFree() }
    }

    /// Leaving the window: stop the daemon streaming this terminal to us.
    func release() {
        released = true
        if let id, session != nil { Daemon.shared.detach(id) }
        id = nil
    }

    private func start() async {
        let handler: Daemon.Handler = { [weak self] in self?.receive($0) }
        let d = Daemon.shared
        id = nil
        sentSize = (0, 0)
        let (cols, rows) = size
        if Bench.latencyRequested {
            if case let .opened(t) = await d.request(.open(program: "/bin/cat", cwd: nil, cols: cols, rows: rows), handler: handler) { id = t }
            sendSize()
            Bench.latency(self)
            return
        }
        // Attach to the session's running terminal. An ended one keeps its last screen until someone resumes it.
        guard let session, let t = d.sessions.first(where: { $0.id == session })?.terminal,
              case .attached = await d.request(.attach(id: t), handler: handler) else { return }
        if released { d.detach(t); return }  // left the window while attaching
        id = t
        sendSize()
    }

    private func receive(_ event: Daemon.Event) {
        switch event {
        case let .draw(latest, appliedAt):
            grid = latest
            lastFrameAt = appliedAt
            draw(onPresented: onPresent)
            onPresent = nil
            sayChanged()
        case .exited:
            id = nil  // the session turns ended; the window offers to resume it
        case .disconnected:
            // The daemon died or was replaced. Daemon reconnects; `follow` reattaches if the terminal survived.
            id = nil
            if session == nil { Task { try? await Task.sleep(for: .milliseconds(500)); await start() } }
        }
    }

    // MARK: VoiceOver

    /// Metal has nothing to read, so the screen is offered as text: read line by line (VO-arrows), with the insertion
    /// point at the cursor, and new output spoken as it arrives while the terminal has focus, as Terminal.app does.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? {
        ["Terminal", Daemon.shared.sessions.first { $0.id == session }?.title].compactMap { $0 }.joined(separator: ", ")
    }
    override func accessibilityValue() -> Any? { Self.words(grid) }
    override func accessibilityNumberOfCharacters() -> Int { Self.words(grid).utf16.count }
    override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: accessibilityNumberOfCharacters()) }
    override func accessibilitySelectedText() -> String? { "" }
    override func accessibilityInsertionPointLineNumber() -> Int { grid.cursor.row }
    override func accessibilitySelectedTextRange() -> NSRange {
        let lines = Self.lines(grid), starts = Self.starts(lines), row = min(grid.cursor.row, lines.count - 1)
        guard row >= 0 else { return NSRange(location: 0, length: 0) }
        return NSRange(location: starts[row] + String(lines[row].unicodeScalars.prefix(grid.cursor.col)).utf16.count, length: 0)
    }
    override func accessibilityLine(for index: Int) -> Int {
        max(0, (Self.starts(Self.lines(grid)).lastIndex { $0 <= index }) ?? 0)
    }
    override func accessibilityRange(forLine line: Int) -> NSRange {
        let lines = Self.lines(grid)
        guard lines.indices.contains(line) else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: Self.starts(lines)[line], length: lines[line].utf16.count + (line < lines.count - 1 ? 1 : 0))
    }
    override func accessibilityString(for range: NSRange) -> String? {
        let text = Self.words(grid) as NSString
        guard range.location != NSNotFound, range.location <= text.length else { return nil }
        return text.substring(with: NSIntersectionRange(range, NSRange(location: 0, length: text.length)))
    }
    /// The rows the range covers, full width: VoiceOver's cursor box.
    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let renderer, let window else { return .zero }
        let first = accessibilityLine(for: range.location), last = accessibilityLine(for: max(range.location, NSMaxRange(range) - 1))
        let h = CGFloat(renderer.cellSize.y) / max(1, metal.contentsScale)
        let top = bounds.height - Self.padding - CGFloat(first) * h
        let rect = NSRect(x: 0, y: top - CGFloat(last - first + 1) * h, width: bounds.width, height: CGFloat(last - first + 1) * h)
        return window.convertToScreen(convert(rect, to: nil))
    }

    /// The screen's lines, trimmed, without the blank ones under the last (or the cursor, whichever is lower).
    nonisolated static func lines(_ grid: Shuttle.Grid) -> [String] {
        var lines = (0..<grid.rows).map { grid.text(row: $0).replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: " +$", with: "", options: .regularExpression) }
        while lines.count > grid.cursor.row + 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }
    nonisolated static func words(_ grid: Shuttle.Grid) -> String { lines(grid).joined(separator: "\n") }
    /// Where each line starts in `words`, in UTF-16 (what NSRange counts).
    nonisolated static func starts(_ lines: [String]) -> [Int] {
        var at = 0
        return lines.map { line in defer { at += line.utf16.count + 1 }; return at }
    }

    /// Lines worth speaking: on screen now, not before, and not the cursor's line (VoiceOver echoes typing itself).
    /// Compared without what's in brackets or isn't a letter or digit, so a spinner or a ticking "(3s · 1.2k tokens)"
    /// isn't news. ponytail: "(2 passed)" → "(3 passed)" stays quiet too; a smarter key if that's missed.
    nonisolated static func fresh(old: [String], new: [String], cursor: Int) -> [String] {
        func key(_ line: String) -> String {
            let bare = line.replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression).lowercased()
            let k = String(bare.unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init))
            return k.isEmpty ? line.trimmingCharacters(in: .whitespaces) : k
        }
        let seen = Set(old.map(key))
        return new.enumerated().filter { $0.offset != cursor && !$0.element.trimmingCharacters(in: .whitespaces).isEmpty && !seen.contains(key($0.element)) }.map(\.element)
    }

    private var changeTold = true
    private var told: [String] = []
    /// At most once a second: output can redraw the screen hundreds of times in one.
    private func sayChanged() {
        guard changeTold, NSWorkspace.shared.isVoiceOverEnabled else { return }
        changeTold = false
        Task {
            try? await Task.sleep(for: .seconds(1))
            changeTold = true
            NSAccessibility.post(element: self, notification: .valueChanged)
            let now = Self.lines(grid)
            // The first look only learns what's there: the screen as it was isn't news.
            let fresh = told.isEmpty ? [] : Self.fresh(old: told, new: now, cursor: grid.cursor.row)
            told = now
            // ponytail: the last 4 new lines a second; a flood (a build log) would otherwise talk for minutes.
            if window?.firstResponder === self, !fresh.isEmpty { announce(fresh.suffix(4).joined(separator: "\n")) }
        }
    }

    // MARK: Input

    override func keyDown(with event: NSEvent) {
        guard let id, let bytes = Self.bytes(for: event, modes: grid.modes) else { return super.keyDown(with: event) }
        Daemon.shared.input(bytes, to: id)
    }

    @objc func paste(_ sender: Any?) {
        guard let id, let copied = NSPasteboard.general.string(forType: .string) else { return }
        var text = copied.replacingOccurrences(of: "\n", with: "\r")
        // A program that asked for bracketed paste (shells, editors) gets it marked, so it isn't run line by line.
        // Escapes go first: pasted text holding the end marker could otherwise end the paste and run the rest.
        if grid.modes.contains(.bracketedPaste) { text = "\u{1b}[200~" + text.replacingOccurrences(of: "\u{1b}", with: "") + "\u{1b}[201~" }
        let bytes = Data(text.utf8)
        Daemon.shared.input(bytes, to: id)
    }

    // MARK: Scrolling

    /// Lines of wheel travel not yet sent (trackpads move a fraction of a line at a time).
    private var wheel: CGFloat = 0

    /// In a shell, the wheel moves through the history. In a full-screen program (the alternate screen) there is no
    /// history: it's reported as wheel events if the program wants the mouse, else sent as arrow keys, as
    /// Terminal.app does, so `less` and `vim` scroll.
    override func scrollWheel(with event: NSEvent) {
        guard let id, let renderer else { return super.scrollWheel(with: event) }
        let lineHeight = CGFloat(renderer.cellSize.y) / max(1, metal.contentsScale)
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / lineHeight : event.scrollingDeltaY
        if delta * wheel < 0 { wheel = 0 }  // turned around: drop what was left over from the other way
        wheel += delta
        let lines = Int(wheel.rounded(.towardZero))
        guard lines != 0 else { return }
        wheel -= CGFloat(lines)
        if let bytes = Self.wheel(lines, at: cell(at: convert(event.locationInWindow, from: nil)), modes: grid.modes) {
            Daemon.shared.input(bytes, to: id)
        } else {
            // ponytail: the scroll position is the terminal's, shared by everyone watching it (a second window, a
            // paired phone), as alacritty keeps one; a per-viewer offset if that ever bothers anyone.
            Daemon.shared.scroll(id, lines: Int32(lines))
        }
    }

    /// What the wheel sends to the program, or nil when it should scroll the history instead. A program that wants the
    /// mouse gets wheel events (SGR or X10); a full-screen program that doesn't gets arrow keys.
    static func wheel(_ lines: Int, at: (col: Int, row: Int), modes: Shuttle.Grid.Modes) -> Data? {
        guard lines != 0 else { return nil }
        if modes.contains(.mouse) {
            let button = lines > 0 ? 64 : 65
            let one = modes.contains(.sgrMouse)
                ? Data("\u{1b}[<\(button);\(at.col + 1);\(at.row + 1)M".utf8)
                : Data([0x1b, 0x5b, 0x4d, UInt8(32 + button), UInt8(min(255, 33 + at.col)), UInt8(min(255, 33 + at.row))])
            return Array(repeating: one, count: abs(lines)).reduce(Data(), +)
        }
        guard modes.contains(.altScreen) else { return nil }
        let key = modes.contains(.appCursor) ? (lines > 0 ? "\u{1b}OA" : "\u{1b}OB") : (lines > 0 ? "\u{1b}[A" : "\u{1b}[B")
        return Data(String(repeating: key, count: abs(lines)).utf8)
    }

    /// The grid cell under a point in the view (clamped to the grid).
    private func cell(at point: NSPoint) -> (col: Int, row: Int) {
        guard let renderer else { return (0, 0) }
        let scale = max(1, metal.contentsScale)
        let x = (point.x - Self.padding) * scale / CGFloat(renderer.cellSize.x)
        let y = (bounds.height - point.y - Self.padding) * scale / CGFloat(renderer.cellSize.y)
        return (max(0, min(grid.cols - 1, Int(x))), max(0, min(grid.rows - 1, Int(y))))
    }

    /// What a key sends to the program, xterm's way: cursor keys in application mode when the program asked (DECCKM),
    /// and Shift, Option and Control as a modifier parameter (`ESC [1;5C` is Control-Right).
    static func bytes(for event: NSEvent, modes: Shuttle.Grid.Modes = []) -> Data? {
        if event.modifierFlags.contains(.command) { return nil }
        let esc = "\u{1b}"
        let flags = event.modifierFlags
        let mod = 1 + (flags.contains(.shift) ? 1 : 0) + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)
        /// A cursor-style key: `ESC [1;m X` with modifiers, `ESC O X` in application mode, else `ESC [ X`.
        func cursor(_ x: String) -> String { mod > 1 ? esc + "[1;\(mod)" + x : esc + (modes.contains(.appCursor) ? "O" : "[") + x }
        /// A tilde key: `ESC [ n ~`, or `ESC [ n ; m ~` with modifiers.
        func tilde(_ n: Int) -> String { mod > 1 ? esc + "[\(n);\(mod)~" : esc + "[\(n)~" }
        /// F1–F4: `ESC O P`…, or `ESC [1;m P`… with modifiers.
        func ss3(_ x: String) -> String { mod > 1 ? esc + "[1;\(mod)" + x : esc + "O" + x }
        // Option-Left/Right jump a word the way macOS terminals send it, which shells bind by default.
        if mod == 3, event.specialKey == .leftArrow { return Data((esc + "b").utf8) }
        if mod == 3, event.specialKey == .rightArrow { return Data((esc + "f").utf8) }
        let special: String? = switch event.specialKey {
        case .upArrow: cursor("A")
        case .downArrow: cursor("B")
        case .rightArrow: cursor("C")
        case .leftArrow: cursor("D")
        case .home: cursor("H")
        case .end: cursor("F")
        case .pageUp: tilde(5)
        case .pageDown: tilde(6)
        case .deleteForward: tilde(3)
        case .f1: ss3("P")
        case .f2: ss3("Q")
        case .f3: ss3("R")
        case .f4: ss3("S")
        case .f5: tilde(15)
        case .f6: tilde(17)
        case .f7: tilde(18)
        case .f8: tilde(19)
        case .f9: tilde(20)
        case .f10: tilde(21)
        case .f11: tilde(23)
        case .f12: tilde(24)
        case .backTab: esc + "[Z"
        case .carriageReturn, .enter, .newline: "\r"
        default: nil
        }
        if let special { return Data(special.utf8) }
        guard let chars = event.characters, let first = chars.unicodeScalars.first,
              !(0xF700...0xF8FF).contains(first.value) else { return nil }  // other function keys: AppKit's private-use range
        return Data(chars.utf8)
    }
}
