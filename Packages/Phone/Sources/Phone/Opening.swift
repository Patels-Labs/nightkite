// SPDX-License-Identifier: Apache-2.0
import Kite
import SwiftUI

/// The opening on iPhone, every cold launch: on the icon's night (it starts on the launch screen's flat blue, so the
/// cut can't be seen) the kite bursts up through the clouds, swings across and steadies over the byline. It leans
/// back, then rushes at you (a tap) until its cloth covers the screen, and sweeps off with its ribbon behind it,
/// uncovering the app, which is already there beneath. The app's own views are never masked.
///
/// `OpeningCurtain` draws any moment of it from the time alone, so it can be rendered frame by frame (PhoneRender).
public enum Opening {
    /// The cloth covers the screen by `covered`; the sky goes behind it, and it's all gone at `end`.
    static let covered = 2.64, uncover = 0.1, end = 3.35
    /// It's drawn on this and scaled to the screen.
    static let canvas = CGSize(width: 390, height: 844)

    /// Worked out once, on first use (a few milliseconds).
    static let flight = Flight([
        .init(at: 0, x: 60, y: 1060, size: 0.16, pull: 7),
        .init(at: 0.12, x: 285, y: 330, size: 0.3, pull: 7.5),
        .init(at: 0.62, x: 110, y: 225, size: 0.34, pull: 8),
        .init(at: 1.02, x: 208, y: 372, size: 0.46, pull: 8.5),
        .init(at: 2.12, x: 178, y: 410, size: 0.42, pull: 11),
        .init(at: 2.36, x: 225, y: 330, size: 5.4, pull: 8.6),
        .init(at: 2.68, x: 1150, y: -2900, size: 6.5, pull: 7),
    ], until: end, wind: .init(start: 0.4, rest: 0.42, gust: 0.8, calm: 1...1.6, x: -1500, y: 900, link: 17))

    /// The two banks of cloud, on `canvas`.
    static let far = Sky.bank(width: canvas.width, radius: 90, count: 6, phase: 0)
    static let near = Sky.bank(width: canvas.width, radius: 100, count: 6, phase: 2)

    /// Whether to play it: not with Reduce Motion, not when it's turned off on this iPhone.
    public static func plays(reduceMotion: Bool) -> Bool {
        !reduceMotion && UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }
    public static let settingKey = "opening"
}

/// The curtain at `t` seconds into the opening.
public struct OpeningCurtain: View {
    let t: Double

    public init(t: Double) { self.t = t }

    public var body: some View {
        GeometryReader { geo in
            let size = geo.size, k = max(size.width / Opening.canvas.width, size.height / Opening.canvas.height)
            ZStack {
                Canvas { ctx, size in Self.draw(&ctx, size: size, scale: k, t: t) }
                byline
                    .opacity(smoothstep(1.15, 1.5, t) * (1 - smoothstep(2.1, 2.3, t)))
                    .offset(y: 177 * k)
            }
            .frame(width: size.width, height: size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, scale: Double, t: Double) {
        let sky = 1 - smoothstep(Opening.covered, Opening.covered + Opening.uncover, t)
        var back = ctx
        back.opacity = sky
        back.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Sky.colors[1]))
        guard t > 0 else { return }

        let w = Opening.canvas.width, h = Opening.canvas.height
        let kite = Opening.flight.at(t), rise = 1 - smoothstep(0, 1.4, t), rush = smoothstep(2.3, 2.75, t)
        ctx.translateBy(x: (size.width - w * scale) / 2, y: (size.height - h * scale) / 2)
        ctx.scaleBy(x: scale, y: scale)
        if sky > 0 {
            var night = ctx
            night.opacity = sky * smoothstep(0, 0.35, t)
            let all = CGRect(x: -w, y: 0, width: 3 * w, height: h)
            night.fill(Path(all), with: .linearGradient(Gradient(stops: [.init(color: Sky.colors[0], location: 0), .init(color: Sky.colors[1], location: 0.6), .init(color: Sky.colors[2], location: 1)]),
                                                         startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            Sky.stars(&night, size: Opening.canvas)
            Sky.glow(&night, at: CGPoint(x: (195 + kite.x) / 2, y: (400 + kite.y) / 2), radius: 330)
            night.opacity = sky * 0.6
            Sky.clouds(night, Opening.far, y: 790 + 60 * rise + 260 * rush, color: Sky.far)
        }
        kite.draw(in: &ctx)
        if sky > 0 {
            var front = ctx
            front.opacity = sky
            Sky.clouds(front, Opening.near, y: 850 + 150 * rise + 520 * rush, color: Sky.near)
        }
    }

    private var byline: some View {
        Text("A \(Text("Patel’s Labs").fontWeight(.heavy).foregroundStyle(Color(red: 1, green: 0.875, blue: 0.494))) App")
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .fixedSize()
    }
}

/// Plays the opening over the app once, then takes itself away. The app runs (and connects) beneath it all along.
public struct OpeningOverlay: View {
    let done: () -> Void
    @State private var start: Date?
    @AppStorage("haptics") private var haptics = true

    public init(done: @escaping () -> Void) { self.done = done }

    public var body: some View {
        GeometryReader { geo in overlay(upright: geo.size.height > geo.size.width) }.ignoresSafeArea()
    }

    /// It's composed for a phone held upright; launched on its side, the app just opens.
    private func overlay(upright: Bool) -> some View {
        TimelineView(.animation) { tl in
            let t = start.map { tl.date.timeIntervalSince($0) } ?? 0
            OpeningCurtain(t: t)
                .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: haptics && t >= 2.5)
        }
        .task {
            guard upright else { done(); return }
            await Task.detached(priority: .userInitiated) { _ = (Opening.flight, Opening.far, Opening.near) }.value  // off the main thread: the app is starting too
            start = .now
            try? await Task.sleep(for: .seconds(Opening.end))
            done()
        }
    }
}
