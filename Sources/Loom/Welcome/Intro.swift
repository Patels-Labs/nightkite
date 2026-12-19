// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVFoundation
import LoomKit
import SwiftUI

/// Loom's opening, once in the life of a Mac: the screen dims, three pale threads hang slack down the screen, two
/// white ones and then the orange one are shot across them, over and under, and all six pull taut at once into
/// Loom's mark, exactly where the welcome's icon sits. A bloom of light spreads from it and the window comes in under
/// it; the drawn mark gives way to the real icon. Then the welcome writes itself in.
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
    /// The threads pull taut at `cinch`; the window comes in under the bloom; then the drawn mark and the dimmer go.
    /// The threads are laid one every `beat`, each overlapping the last, and pull taut just after the orange lands.
    /// Unhurried, as the browsers' openings are (Dia scores its own over 5-9 s): about 8 s in all.
    static let beat = 0.6, cinch = 5.0
    private static let revealStart = cinch + 0.6, revealLength = 1.2, end = cinch + 3.0

    /// Where the welcome's icon is, in the window's content (top-left origin), as it lays out: the threads land on it.
    @ObservationIgnored var iconFrame: CGRect?
    /// The mark's centre in the carrier (top-left origin).
    private(set) var mark = CGPoint.zero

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
        guard Self.override != "0", !Self.automated, !Motion.reduced, !NSWorkspace.shared.isVoiceOverEnabled, !NSApp.isHidden else { return false }
        // The threads land on the welcome's icon: no welcome to come (it's been done), no opening.
        return replay || Self.override == "1"
            || (!UserDefaults.standard.bool(forKey: Self.seenKey) && !UserDefaults.standard.bool(forKey: Welcome.key))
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
        // At once, cancelling a fade-in still running from an opening just ended.
        NSAnimationContext.runAnimationGroup { $0.duration = 0; window.animator().alphaValue = 0 }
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
        guard let screen = window.screen else { finish(); return }
        let carrier = Self.overlay(frame: screen.frame, level: window.level)
        let host = NSHostingView(rootView: ThreadsView(intro: self))
        host.frame = CGRect(origin: .zero, size: screen.frame.size)
        host.autoresizingMask = [.width, .height]
        carrier.contentView = host
        self.carrier = carrier
        place()

        do {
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

    /// The mark lands on the welcome's icon (the window's centre if it isn't there).
    private func place() {
        guard let window, let carrier else { return }
        let icon = iconFrame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: window.frame.width / 2, y: window.frame.height / 2)
        mark = CGPoint(x: window.frame.minX + icon.x - carrier.frame.minX, y: carrier.frame.maxY - (window.frame.maxY - icon.y))
    }

    /// The light keeps to the window while SwiftUI is still placing it.
    private func follow() {
        guard let window, let screen = window.screen else { return }
        carrier?.setFrame(screen.frame, display: false)
        dimmer?.setFrame(screen.frame, display: false)
        place()
    }

    private func tick() {
        guard let startedAt, let window else { finish(); return }
        let t = CACurrentMediaTime() - startedAt
        time = t
        let shown = Self.smooth(Self.revealStart, Self.revealStart + Self.revealLength, t)
        window.alphaValue = shown
        light = 1 - Self.smooth(Self.revealStart + 0.7, Self.end - 0.1, t)
        if shown > 0.3, !shownYet { shownYet = true }  // far enough in for the welcome to be seen
        if t < 0.5 { place() }  // the welcome may still be laying out
        dimmer?.alphaValue = 0.72 * Self.smooth(0, 1.2, t) * (1 - Self.smooth(Self.revealStart + 0.4, Self.end, t))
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

    static func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double {
        let x = min(1, max(0, (t - a) / (b - a)))
        return x * x * (3 - 2 * x)
    }
}

/// The threads, drawn over the whole screen on the opening's clock. They're the icon's own (`Loom.icon`): three pale
/// warps, two white wefts and the orange agent's, each a capsule; a warp lies over a weft where (i + j) is even.
private struct ThreadsView: View {
    let intro: Intro

    /// Points per unit of the icon's 1024 canvas, as the 128 pt icon draws it (its art is inset to the tile and
    /// scaled 1.18 in `icon.json`): measured off the welcome.
    static let unit = 0.1187
    static let gap = 170 * unit, length = 580 * unit, thick = 124 * unit
    static let warp = Color(red: 0.796, green: 0.851, blue: 1), weft = Color.white, agent = Color(red: 1, green: 0.478, blue: 0.180)

    var body: some View {
        let t = intro.time, at = intro.mark, light = intro.light
        Canvas { ctx, size in Self.draw(&ctx, size: size, t: t, at: at) }
            .opacity(light)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    private struct Thread {
        var points: [CGPoint]
        var width: CGFloat
        var color: Color
        var path: Path { var p = Path(); p.addLines(points); return p }
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double, at c: CGPoint) {
        // The cinch: a fast spring that settles softly, a touch past taut and back.
        let pull = t < Intro.cinch ? 0 : Spring(duration: 0.6, bounce: 0.18).value(target: 1.0, time: t - Intro.cinch)
        let slack = 1 - min(pull, 1)
        let spread = 1 + 8 * slack                                   // the threads' spacing, ×9 while slack
        let reach = max(size.width, size.height)                     // half a slack thread: past the screen
        let half = length / 2 - thick / 2 + (reach - length / 2) * slack
        let width = max(1.5, 2.5 + (thick - 2.5) * pull)
        let sway = 16 * slack

        func ease(_ x: Double) -> Double { let x = min(1, max(0, x)); return 1 - pow(1 - x, 3) }
        // Laying a thread: a gentler ease, so each is still settling as the next one starts.
        func lay(_ x: Double) -> Double { let x = min(1, max(0, x)); return 1 - (1 - x) * (1 - x) }
        let beat = Intro.beat

        // Warps: centre, left, right, each unrolling down from above.
        var warps: [Thread] = []
        for i in 0..<3 {
            let x0 = c.x + CGFloat(i - 1) * gap * spread
            let grow = lay((t - 0.6 - beat * [1, 0, 2][i]) / 1.4)
            let top = c.y - half, bottom = top + 2 * half * grow
            let points = (Array(stride(from: top, to: bottom, by: 8)) + [max(top, bottom)]).map { y in
                CGPoint(x: x0 + sway * sin(y * 0.011 + t * 1.0 + Double(i) * 2.1), y: y)
            }
            warps.append(Thread(points: points, width: width, color: warp))
        }
        // Wefts: the top white from the left, the bottom from the right, the orange last, each shot across.
        var wefts: [Thread] = []
        for (j, n, dir, color) in [(0, 3.0, 1.0, weft), (2, 4.0, -1.0, weft), (1, 5.0, 1.0, agent)] {
            let start = 0.6 + beat * n
            let y0 = c.y + CGFloat(j - 1) * gap * spread
            let run = lay((t - start) / 1.2)
            let from = c.x - dir * half, to = from + dir * 2 * half * run
            let points = (Array(stride(from: from, to: to, by: dir * 8)) + [to]).map { x in
                CGPoint(x: x, y: y0 + sway * 0.8 * sin(x * 0.009 + t * 1.2 + Double(j) * 1.3))
            }
            wefts.append(Thread(points: points, width: width, color: color))
        }

        // Bloom: as the threads land, warm light spreads from the mark past the window and settles into the
        // welcome's sky (`WelcomeSky`), which comes in under it.
        let b = (t - Intro.cinch - 0.45) / 1.4
        if b > 0 {
            let r = 30 + reach * 0.7 * ease(b)
            let a = 0.55 * Intro.smooth(0, 0.08, b) * (1 - Intro.smooth(0.1, 0.7, b))
            ctx.drawLayer { l in
                l.blendMode = .plusLighter
                l.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                       with: .radialGradient(Gradient(colors: [.white.opacity(a), agent.opacity(a * 0.45), warp.opacity(a * 0.15), .clear]),
                                             center: c, startRadius: 0, endRadius: r))
            }
        }

        func stroke(_ l: inout GraphicsContext, _ th: Thread) {
            l.stroke(th.path, with: .color(th.color), style: StrokeStyle(lineWidth: th.width, lineCap: .round, lineJoin: .round))
        }

        // Glow while they're light, gone by the time they're the mark.
        let glow = 1 - Intro.smooth(Intro.cinch + 0.2, Intro.cinch + 1.0, t)
        if glow > 0 {
            ctx.drawLayer { l in
                l.addFilter(.blur(radius: 12))
                l.blendMode = .plusLighter
                l.opacity = 0.9 * glow
                for th in warps + wefts { stroke(&l, th) }
            }
        }

        // The cloth, with the icon's soft shadow under it, then each warp that lies over a weft laid back on top,
        // casting its own shadow on the weft.
        var cloth = ctx
        cloth.addFilter(.shadow(color: .black.opacity(0.35), radius: 6, y: 3))
        cloth.drawLayer { l in
            for th in warps + wefts { stroke(&l, th) }
            for i in 0..<3 {
                for j in 0..<3 where (i + j) % 2 == 0 {
                    let y0 = c.y + CGFloat(j - 1) * gap * spread
                    let x = c.x + CGFloat(i - 1) * gap * spread + sway * sin(y0 * 0.011 + t * 1.0 + Double(i) * 2.1)
                    let y = y0 + sway * 0.8 * sin(x * 0.009 + t * 1.2 + Double(j) * 1.3)
                    var over = l
                    over.clip(to: Path(CGRect(x: x - width - 30, y: y - width / 2 - 0.5, width: 2 * width + 60, height: width + 1)))
                    over.addFilter(.shadow(color: .black.opacity(0.4), radius: 3))
                    stroke(&over, warps[i])
                }
            }
        }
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
