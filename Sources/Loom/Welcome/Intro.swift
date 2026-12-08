import AppKit
import AVFoundation
import LoomKit
import SwiftUI

/// Loom's opening, once in the life of a Mac: the screen dims, a shuttle of light gathers where the window will be,
/// threads weave its frame (`Weave.metal`), and the real window is revealed through the light. Then the welcome.
///
/// The window is the destination: it's held clear from its first frame and shown through the light, never replaced.
/// The light lives in a click-through carrier window around it, over a dimmer that covers the screen. Anything that
/// could strand the window hidden (no first frame, losing focus, moving it, Escape) ends the opening at once.
/// `LOOM_INTRO=1` plays it again; `0` never. Snapshots, the latency bench and Reduce Motion skip it.
@MainActor @Observable final class Intro {
    static let shared = Intro()

    enum Phase { case idle, playing, done }
    private(set) var phase = Phase.idle
    /// Seconds into the opening: the shader's clock.
    private(set) var time = 0.0
    /// The light's own fade, out as the window comes in.
    private(set) var light = 1.0
    /// The window has started to come in (or there was no opening): the welcome may begin.
    var revealed: Bool { phase != .playing || shownYet }
    private var shownYet = false

    static let seenKey = "introSeen"
    /// The window comes in under the cloth over 1.2 s, so its own edge is there before the light thins away; then
    /// the dimmer lifts.
    private static let revealStart = 2.5, revealLength = 1.2, end = 4.6
    private static let margin: CGFloat = 80
    /// The reach of a Tahoe window's continuous corner (measured; `Weave.metal` draws its curve).
    private static let corner: CGFloat = 34

    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var carrier: NSWindow?
    @ObservationIgnored private var dimmer: NSWindow?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var startedAt: CFTimeInterval?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var escape: Any?
    @ObservationIgnored private var watchdog: DispatchWorkItem?
    @ObservationIgnored private var sound: AVAudioPlayer?

    static let soundKey = "introSound"
    /// The opening's sound (`scripts/opening-sound.swift` renders it), in step with the light. Off in Settings.
    static var soundOn: Bool { UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true }

    private static var override: String? { ProcessInfo.processInfo.environment["LOOM_INTRO"] }
    static var automated: Bool { Snapshot.path != nil || Bench.latencyRequested }

    private func eligible(replay: Bool) -> Bool {
        guard Self.override != "0", !Self.automated, !Motion.reduced, !NSApp.isHidden else { return false }
        return replay || Self.override == "1" || !UserDefaults.standard.bool(forKey: Self.seenKey)
    }

    /// The main window, as it joins the screen: held clear before its first frame if the opening will play.
    func prepare(_ window: NSWindow) {
        guard phase == .idle, eligible(replay: false) else { phase = .done; return }
        play(window)
    }

    /// Welcome ▸ Show Again: the light again, over the window where it is.
    func replay() {
        guard phase != .playing, eligible(replay: true),
              let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) else { return }
        play(window)
    }

    private func play(_ window: NSWindow) {
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        self.window = window
        phase = .playing
        time = 0
        light = 1
        shownYet = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        // If the window never reaches the screen, give it back rather than leave it clear.
        let dog = DispatchWorkItem { [weak self] in if self?.startedAt == nil { self?.finish() } }
        watchdog = dog
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: dog)
        // Ready before the first frame, so starting it costs nothing; no device or file just means silence.
        sound = Self.soundOn ? Bundle.main.url(forResource: "Opening", withExtension: "m4a").flatMap { try? AVAudioPlayer(contentsOf: $0) } : nil
        sound?.prepareToPlay()
        waitForScreen(tries: 0)
    }

    /// SwiftUI orders the window in just after it's dressed; start once it's there and laid out.
    private func waitForScreen(tries: Int) {
        guard phase == .playing, let window else { return }
        if window.isVisible, window.frame.width > 0 { present(window); return }
        guard tries < 60 else { finish(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.waitForScreen(tries: tries + 1) }
    }

    private func present(_ window: NSWindow) {
        guard carrier == nil else { return }  // a stale wait from an earlier run
        let frame = window.frame.insetBy(dx: -Self.margin, dy: -Self.margin)
        let carrier = Self.overlay(frame: frame, level: window.level)
        let host = NSHostingView(rootView: weave(for: window))
        host.frame = CGRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        carrier.contentView = host
        self.carrier = carrier

        if let screen = window.screen {
            let dimmer = Self.overlay(frame: screen.frame, level: window.level)
            dimmer.backgroundColor = .black
            dimmer.alphaValue = 0
            // Under the window: the desktop and every other window go dark, the window comes in bright.
            dimmer.order(.below, relativeTo: window.windowNumber)
            self.dimmer = dimmer
        }
        carrier.order(.above, relativeTo: window.windowNumber)

        let center = NotificationCenter.default
        let ends: [(Notification.Name, AnyObject?)] = [
            (NSApplication.didResignActiveNotification, nil), (NSApplication.didHideNotification, nil),
            (NSWindow.didMoveNotification, window), (NSWindow.didResizeNotification, window), (NSWindow.willCloseNotification, window),
        ]
        let settling: Set<Notification.Name> = [NSWindow.didMoveNotification, NSWindow.didResizeNotification]
        for (name, object) in ends {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // SwiftUI may still size and place the window in the first moments; that isn't the user.
                    if settling.contains(name), let s = self?.startedAt, CACurrentMediaTime() - s < 0.3 { self?.follow(); return }
                    self?.finish()
                }
            })
        }
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.finish()
            return nil
        }

        startedAt = CACurrentMediaTime()
        sound?.play()  // the wall clock leads; the sound just starts with it
        watchdog?.cancel()
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func weave(for window: NSWindow) -> WeaveView {
        WeaveView(intro: self, box: CGSize(width: window.frame.width / 2, height: window.frame.height / 2), radius: Self.corner)
    }

    /// The light keeps to the window while SwiftUI is still placing it.
    private func follow() {
        guard let window, let carrier else { return }
        carrier.setFrame(window.frame.insetBy(dx: -Self.margin, dy: -Self.margin), display: false)
        (carrier.contentView as? NSHostingView<WeaveView>)?.rootView = weave(for: window)
        if let screen = window.screen { dimmer?.setFrame(screen.frame, display: false) }
    }

    private func tick() {
        guard let startedAt, let window else { finish(); return }
        let t = CACurrentMediaTime() - startedAt
        time = t
        let shown = Self.smooth(Self.revealStart, Self.revealStart + Self.revealLength, t)
        window.alphaValue = shown
        light = 1 - Self.smooth(Self.revealStart + 0.9, Self.end - 0.1, t)
        if shown > 0.3, !shownYet { shownYet = true }  // far enough in for the welcome to be seen
        dimmer?.alphaValue = 0.72 * Self.smooth(0, 1, t) * (1 - Self.smooth(Self.revealStart + 1.0, Self.end, t))
        if t >= Self.end { finish(early: false) }
    }

    /// Ends the opening from wherever it is: the window in, the light and the dimmer out, quickly if cut short.
    /// `early`: cut short (Escape, focus lost…), so the sound fades too; at the natural end its tail rings on.
    private func finish(early: Bool = true) {
        guard phase == .playing else { return }
        phase = .done
        if let sound {
            // Held until it's done: releasing a playing player stops it. Cut short it fades; else its tail rings on.
            if early { sound.setVolume(0, fadeDuration: 0.2) }
            let left = early ? 0.25 : max(0, sound.duration - sound.currentTime) + 0.1
            DispatchQueue.main.asyncAfter(deadline: .now() + left) { sound.stop() }
        }
        sound = nil
        timer?.invalidate()
        timer = nil
        watchdog?.cancel()
        startedAt = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        window?.ignoresMouseEvents = false
        let leaving = [carrier, dimmer].compactMap { $0 }
        carrier = nil
        dimmer = nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.quick.spec.duration
            window?.animator().alphaValue = 1
            leaving.forEach { $0.animator().alphaValue = 0 }
        } completionHandler: {
            MainActor.assumeIsolated { leaving.forEach { $0.orderOut(nil) } }
        }
    }

    private static func overlay(frame: CGRect, level: NSWindow.Level) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.isExcludedFromWindowsMenu = true
        w.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        w.level = level
        return w
    }

    private static func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double {
        let x = min(1, max(0, (t - a) / (b - a)))
        return x * x * (3 - 2 * x)
    }
}

/// The light itself: one full-carrier shader, its clock the opening's.
private struct WeaveView: View {
    let intro: Intro
    /// The window's half-size, around the carrier's centre.
    let box: CGSize
    let radius: CGFloat

    var body: some View {
        GeometryReader { g in
            Rectangle()
                .fill(.black)
                .colorEffect(ShaderLibrary.weave(.float2(g.size), .float(intro.time), .float2(box), .float(radius),
                                                 .color(Ink.ink.color), .float(intro.light)))
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Put behind the main window's content: hands the window to `Intro` as it joins the screen, before its first frame.
struct IntroAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Anchor() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, Intro.shared.phase == .idle { Intro.shared.prepare(window) }
        }
    }
}
