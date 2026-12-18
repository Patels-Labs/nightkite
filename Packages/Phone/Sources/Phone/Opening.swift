// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// Loom's opening on iPhone, every cold launch, in the Mac's opening's motion (`Intro.swift`), quicker: on the icon's
/// blue (the launch screen's, so the cut can't be seen) three pale threads unroll slack down the screen, swaying, and
/// the two white ones and then the orange are shot across them, over and under. All six pull taut at once into the
/// mark (a tap), a bloom of light spreads from it, and the curtain fades onto the app, which is already there beneath.
/// Only the curtain moves; the app's own views are never masked.
///
/// `OpeningCurtain` draws any moment of it from the time alone, so it can be rendered frame by frame (PhoneRender).
public enum Opening {
    /// A beat of blue first, so launch work can't swallow the start of it.
    static let lead = 0.15
    /// The threads are laid one every `beat`, each overlapping the last.
    static let beat = 0.22
    /// The threads pull taut (a tap), then the curtain fades onto the app, and it's gone.
    static let cinch = lead + 1.75, reveal = cinch + 0.9, end = reveal + 0.55

    /// Whether to play it: not with Reduce Motion, not when it's turned off on this iPhone.
    public static func plays(reduceMotion: Bool) -> Bool {
        !reduceMotion && UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }
    public static let settingKey = "opening"

    static let blue = Color(red: 0.16471, green: 0.36863, blue: 0.96078)
    static let warp = Color(red: 0.796, green: 0.851, blue: 1)
    static let agent = Color(red: 1, green: 0.478, blue: 0.180)

    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
    /// Out of the gate quickly, settling in.
    static func out(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
    /// Laying a thread: a gentler ease, so each is still settling as the next starts.
    static func lay(_ x: Double) -> Double { let x = clamp(x); return 1 - (1 - x) * (1 - x) }
    static func smooth(_ a: Double, _ b: Double, _ t: Double) -> Double { let x = clamp((t - a) / (b - a)); return x * x * (3 - 2 * x) }
}

/// The curtain at `t` seconds into the opening.
public struct OpeningCurtain: View {
    let t: Double

    public init(t: Double) { self.t = t }

    // The mark's threads, taut, in points: 34 apart, 24 thick, 116 long (the icon's proportions).
    static let gap = 34.0, thick = 24.0, length = 116.0

    public var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let c = CGPoint(x: size.width / 2, y: (size.height * 0.45).rounded())
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in Self.draw(&ctx, size: size, centre: c, t: t - Opening.lead) }
                byline(t - Opening.lead).position(x: c.x, y: c.y + 98)
            }
            .frame(width: size.width, height: size.height)
        }
        .opacity(1 - Opening.smooth(Opening.reveal, Opening.end, t))
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Thread {
        var points: [CGPoint]
        var width: CGFloat
        var color: Color
        var path: Path { var p = Path(); p.addLines(points); return p }
    }

    /// `t` from the end of the lead.
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, centre c: CGPoint, t: Double) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Opening.blue))

        // The icon's blueprint grid, edge to edge, the mark's centre in the middle of a cell.
        let pitch = gap / 1.5
        var grid = Path()
        var x = c.x + pitch / 2 - (((c.x + pitch / 2) / pitch).rounded(.down)) * pitch
        while x < size.width { grid.addRect(CGRect(x: x, y: 0, width: 1, height: size.height)); x += pitch }
        var y = c.y + pitch / 2 - (((c.y + pitch / 2) / pitch).rounded(.down)) * pitch
        while y < size.height { grid.addRect(CGRect(x: 0, y: y, width: size.width, height: 1)); y += pitch }
        ctx.fill(grid, with: .color(.white.opacity(0.16 * Opening.smooth(0, 0.6, t))))

        // The cinch: a fast spring that settles softly, a touch past taut and back.
        let cinch = Opening.cinch - Opening.lead
        let pull = t < cinch ? 0 : Spring(duration: 0.6, bounce: 0.18).value(target: 1.0, time: t - cinch)
        let slack = 1 - min(pull, 1)
        let spread = 1 + max(0, size.width * 0.3 / gap - 1) * slack   // slack, the outer warps sit a third out
        let reach = max(size.width, size.height)                      // half a slack thread: past the screen
        let half = length / 2 - thick / 2 + (reach - length / 2) * slack
        let width = max(2, 3 + (thick - 3) * pull)
        let sway = 10 * slack
        let beat = Opening.beat

        // Warps: centre, left, right, each unrolling down from above.
        func warpX(_ i: Int, _ y: CGFloat) -> CGFloat { c.x + CGFloat(i - 1) * gap * spread + sway * sin(y * 0.011 + t * 1.6 + Double(i) * 2.1) }
        var warps: [Thread] = []
        for i in 0..<3 {
            let grow = Opening.lay((t - beat * [1, 0, 2][i]) / 0.8)
            let top = c.y - half, bottom = top + 2 * half * grow
            let points = (Array(stride(from: top, to: bottom, by: 8)) + [max(top, bottom)]).map { CGPoint(x: warpX(i, $0), y: $0) }
            warps.append(Thread(points: points, width: width, color: Opening.warp))
        }
        // Wefts: the top white from the left, the bottom from the right, the orange last, each shot across.
        func weftY(_ j: Int, _ x: CGFloat) -> CGFloat { c.y + CGFloat(j - 1) * gap * spread + sway * 0.8 * sin(x * 0.009 + t * 1.9 + Double(j) * 1.3) }
        var wefts: [Thread] = []
        for (j, n, dir, color) in [(0, 3.0, 1.0, Color.white), (2, 4.0, -1.0, .white), (1, 5.0, 1.0, Opening.agent)] {
            let run = Opening.lay((t - beat * n) / 0.6)
            let from = c.x - dir * half, to = from + dir * 2 * half * run
            let points = (Array(stride(from: from, to: to, by: dir * 8)) + [to]).map { CGPoint(x: $0, y: weftY(j, $0)) }
            wefts.append(Thread(points: points, width: width, color: color))
        }

        // Bloom: as the threads land, light spreads from the mark over the screen and fades.
        let b = (t - cinch - 0.3) / 1.0
        if b > 0 {
            let r = 30 + reach * 0.7 * Opening.out(b)
            let a = 0.55 * Opening.smooth(0, 0.08, b) * (1 - Opening.smooth(0.1, 0.7, b))
            ctx.drawLayer { l in
                l.blendMode = .plusLighter
                l.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                       with: .radialGradient(Gradient(colors: [.white.opacity(a), Opening.agent.opacity(a * 0.45), Opening.warp.opacity(a * 0.15), .clear]),
                                             center: c, startRadius: 0, endRadius: r))
            }
        }

        func stroke(_ l: inout GraphicsContext, _ th: Thread) {
            l.stroke(th.path, with: .color(th.color), style: StrokeStyle(lineWidth: th.width, lineCap: .round, lineJoin: .round))
        }

        // Glow while they're light, gone by the time they're the mark.
        let glow = 1 - Opening.smooth(cinch + 0.15, cinch + 0.8, t)
        if glow > 0 {
            ctx.drawLayer { l in
                l.addFilter(.blur(radius: 8))
                l.blendMode = .plusLighter
                l.opacity = 0.9 * glow
                for th in warps + wefts { stroke(&l, th) }
            }
        }

        // The cloth, with the icon's soft shadow under it; then each warp that lies over a weft ((i + j) even) laid
        // back on top at their crossing, so a weft's tip slides under it the moment it gets there.
        var cloth = ctx
        cloth.addFilter(.shadow(color: .black.opacity(0.3), radius: 5, y: 2))
        cloth.drawLayer { l in
            for th in warps + wefts { stroke(&l, th) }
            for i in 0..<3 {
                for j in 0..<3 where (i + j) % 2 == 0 {
                    let x = warpX(i, c.y + CGFloat(j - 1) * gap * spread)
                    let y = weftY(j, x)
                    var over = l
                    over.clip(to: Path(CGRect(x: x - width - 20, y: y - width / 2 - 0.5, width: 2 * width + 40, height: width + 1)))
                    over.addFilter(.shadow(color: .black.opacity(0.35), radius: 2))
                    stroke(&over, warps[i])
                }
            }
        }
    }

    /// "A Patel’s Labs App", letter by letter, rising in under the mark once it's taut.
    private func byline(_ t: Double) -> some View {
        let parts: [(String, Bool)] = [("A ", false), ("Patel’s Labs", true), (" App", false)]
        var letters: [(Character, Bool)] = []
        for (text, lab) in parts { for ch in text { letters.append((ch, lab)) } }
        return HStack(alignment: .lastTextBaseline, spacing: 0) {
            ForEach(Array(letters.enumerated()), id: \.offset) { i, l in
                let p = Opening.out((t - (Opening.cinch - Opening.lead) - 0.15 - 0.018 * Double(i)) / 0.35)
                Text(String(l.0))
                    .font(.system(size: 14, weight: l.1 ? .heavy : .semibold, design: .rounded))
                    .foregroundStyle(l.1 ? Opening.agent : .white.opacity(0.72))
                    .opacity(p)
                    .offset(y: 7 * (1 - p))
            }
        }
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
        TimelineView(.animation) { tl in
            let t = start.map { tl.date.timeIntervalSince($0) } ?? 0
            OpeningCurtain(t: t)
                .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: haptics && t >= Opening.cinch)
        }
        .task {
            start = .now
            try? await Task.sleep(for: .seconds(Opening.end))
            done()
        }
    }
}
