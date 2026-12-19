// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVFoundation
import Kite
import NightKit
import SwiftUI

/// Nightkite's opening, once in the life of a Mac: the screen dims to night, clouds rise along its foot, and the icon's
/// kite bursts up through them. It loops across the sky on real wind (`Flight`), comes in close and hangs there a
/// moment, then shrinks and flies home to exactly where the welcome's icon sits, in the icon's own pose, as the window
/// comes in under it; the drawn kite gives way to the real icon. Then the welcome writes itself in.
///
/// The window is the destination: it's held clear from its first frame and shown through the light, never replaced.
/// The light lives in a click-through carrier window around it, over a dimmer that covers the screen. Anything that
/// could strand the window hidden (no first frame, losing focus, moving it, Escape) ends the opening at once.
/// `LOOM_INTRO=1` plays it again; `0` never. Snapshots (but `--snapshot-opening`), the latency bench
/// and Reduce Motion skip it.
@MainActor @Observable final class Intro {
    static let shared = Intro()

    enum Phase { case idle, playing, done }
    private(set) var phase = Phase.idle
    /// Seconds into the opening.
    private(set) var time = 0.0
    /// The welcome's icon comes in as the kite lands on it.
    var icon: Double { phase == .playing ? smoothstep(5.3, 5.55, time) : 1 }
    /// The window has started to come in (or there was no opening): the welcome may begin.
    var revealed: Bool { phase != .playing || shownYet }
    private var shownYet = false

    static let seenKey = "introSeen"
    /// The kite turns for home at `home`; the window comes in under it, and it lands.
    static let home = 4.5
    private static let revealStart = 4.85, revealLength = 0.8, landed = 5.4, end = 6.4

    /// The flight over this screen, home to this mark: worked out again only if either moves.
    @ObservationIgnored private var flown: (mark: CGPoint, screen: CGSize, flight: Flight)?
    func flight(screen: CGSize) -> Flight {
        if let flown, flown.mark == mark, flown.screen == screen { return flown.flight }
        // Drawn on 1440 x 900 and fitted to the screen, but for the last leg, which is the icon's own place and size.
        let k = min(screen.width / 1440, screen.height / 900), dx = (screen.width - 1440 * k) / 2, foot = screen.height - 900 * k
        func tug(_ at: Double, _ x: Double, _ y: Double, _ size: Double, _ pull: Double) -> Flight.Tug {
            .init(at: at, x: dx + x * k, y: foot + y * k, size: size * k, pull: pull)
        }
        let icon = Kite.icon(at: mark, unit: Self.iconUnit)
        let flight = Flight([
            tug(0, 80, 1180, 0.3, 4), tug(0.7, 1090, 330, 0.5, 4.2), tug(1.65, 640, 130, 0.5, 4.6),
            tug(2.3, 330, 420, 0.66, 4.8), tug(2.95, 740, 400, 0.95, 5),
            .init(at: Self.home, x: icon.x, y: icon.y, size: icon.size, pull: 7),
        ], until: Self.end, wind: .init(start: 0.9, rest: 0.56, gust: 1, calm: 4.3...5.2, x: -1300, y: 700, link: 19))
        flown = (mark, screen, flight)
        return flight
    }
    /// This screen's two banks of cloud, made once.
    @ObservationIgnored private var sky: (screen: CGSize, far: Path, near: Path)?
    func clouds(screen: CGSize) -> (screen: CGSize, far: Path, near: Path) {
        if let sky, sky.screen == screen { return sky }
        let radius = 130 * max(1, screen.height) / 900, count = max(5, Int(screen.width / radius))
        let made = (screen, Sky.bank(width: screen.width, radius: radius, count: count, phase: 0), Sky.bank(width: screen.width, radius: radius, count: count, phase: 2))
        sky = made
        return made
    }
    /// Points per unit of the icon's 1024 canvas, in the welcome's 128 pt picture of it (its tile is 824 of 1024).
    static let iconUnit = 128 * 824 / (1024.0 * 1024)

    /// Where the welcome's icon is, in the window's content (top-left origin), as it lays out: the kite lands on it.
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
    static var automated: Bool { Snapshot.path != nil && !Snapshot.opening || Bench.latencyRequested }

    private func eligible(replay: Bool) -> Bool {
        guard Self.override != "0", !Self.automated, !Motion.reduced, !NSWorkspace.shared.isVoiceOverEnabled, !NSApp.isHidden else { return false }
        // The kite lands on the welcome's icon: no welcome to come (it's been done), no opening.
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
        let host = NSHostingView(rootView: NightView(intro: self))
        host.frame = CGRect(origin: .zero, size: screen.frame.size)
        host.autoresizingMask = [.width, .height]
        carrier.contentView = host
        self.carrier = carrier
        place()

        do {
            let dimmer = Self.overlay(frame: screen.frame, level: window.level)
            dimmer.backgroundColor = NSColor(srgbRed: 0.027, green: 0.043, blue: 0.173, alpha: 1)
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

        // Worked out before the clock starts, so the first frames cost nothing.
        _ = (flight(screen: screen.frame.size), clouds(screen: screen.frame.size))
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

    /// The flight keeps to the window while SwiftUI is still placing it.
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
        let shown = smoothstep(Self.revealStart, Self.revealStart + Self.revealLength, t)
        window.alphaValue = shown
        if t > Self.landed, !shownYet { shownYet = true }  // it's home: the welcome writes itself in
        if t < 0.5 { place() }  // the welcome may still be laying out
        dimmer?.alphaValue = 0.8 * smoothstep(0, 0.9, t) * (1 - smoothstep(5, Self.end - 0.1, t))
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

}

/// The sky and the kite, drawn over the whole screen on the opening's clock.
private struct NightView: View {
    let intro: Intro

    var body: some View {
        let t = intro.time
        Canvas { ctx, size in
            // As it lands it eases into the icon's own pose, ribbon and all, so the real icon comes in exactly behind it.
            let kite = intro.flight(screen: size).at(t).eased(to: .icon(at: intro.mark, unit: Intro.iconUnit), by: smoothstep(4.85, 5.35, t))
            let unit = size.height / 900, banks = intro.clouds(screen: size)
            let rise = 1 - smoothstep(0.1, 1.5, t), go = smoothstep(Intro.home, Intro.home + 0.8, t), night = 1 - go
            // The carrier lies over the window, so the sky is away before the window is all in.
            if night > 0 {
                var sky = ctx
                sky.opacity = smoothstep(0.4, 1.4, t) * night
                Sky.stars(&sky, size: size)
                sky.opacity = 0.8 * smoothstep(0.6, 1.6, t) * night
                Sky.glow(&sky, at: CGPoint(x: kite.x, y: kite.y), radius: 460 * unit)
                sky.opacity = 0.5 * night
                Sky.clouds(sky, banks.far, y: size.height - (40 - 180 * rise - 260 * go) * unit, color: Sky.far)
            }
            var flying = ctx
            flying.opacity = 1 - smoothstep(5.55, 5.75, t)
            kite.draw(in: &flying)
            if night > 0 {
                var front = ctx
                front.opacity = night
                Sky.clouds(front, banks.near, y: size.height + (30 + 300 * rise + 340 * go) * unit, color: Sky.near)
            }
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
