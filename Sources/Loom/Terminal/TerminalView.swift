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
        case .exited:
            id = nil  // the session turns ended; the window offers to resume it
        case .disconnected:
            // The daemon died or was replaced. Daemon reconnects; `follow` reattaches if the terminal survived.
            id = nil
            if session == nil { Task { try? await Task.sleep(for: .milliseconds(500)); await start() } }
        }
    }

    // MARK: Input

    override func keyDown(with event: NSEvent) {
        guard let id, let bytes = Self.bytes(for: event) else { return super.keyDown(with: event) }
        Daemon.shared.input(bytes, to: id)
    }

    @objc func paste(_ sender: Any?) {
        guard let id, let text = NSPasteboard.general.string(forType: .string) else { return }
        Daemon.shared.input(Data(text.replacingOccurrences(of: "\n", with: "\r").utf8), to: id)
    }

    /// What a key sends to the program. Cursor keys use normal mode (application mode needs DECCKM from the daemon).
    static func bytes(for event: NSEvent) -> Data? {
        if event.modifierFlags.contains(.command) { return nil }
        let esc = "\u{1b}"
        let special: String? = switch event.specialKey {
        case .upArrow: esc + "[A"
        case .downArrow: esc + "[B"
        case .rightArrow: esc + "[C"
        case .leftArrow: esc + "[D"
        case .home: esc + "[H"
        case .end: esc + "[F"
        case .pageUp: esc + "[5~"
        case .pageDown: esc + "[6~"
        case .deleteForward: esc + "[3~"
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
