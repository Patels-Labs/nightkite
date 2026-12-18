// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// Loom's opening on iPhone, every cold launch: on the icon's blue (the launch screen's, so the cut can't be seen) the
/// mark's threads are laid one at a time, the three pale warps, then the two white wefts and the orange one shot
/// across them, over and under; the mark settles and the byline rises in. Then the orange runs the full width and the
/// cloth parts along it, the top half up and the bottom half down, the way a loom opens its shed for the shuttle,
/// onto the app, which is already there beneath. Only the curtain moves; the app's own views are never masked.
///
/// `OpeningCurtain` draws any moment of it from the time alone, so it can be rendered frame by frame (PhoneRender).
public enum Opening {
    /// A beat of blue first, so launch work can't swallow the start of it.
    static let lead = 0.2
    /// When the orange lands (a light tap), the cloth starts to part (a firmer one), and it's gone.
    static let landed = lead + 1.1, parts = lead + 1.95, end = lead + 2.65

    /// Whether to play it: not with Reduce Motion, not when it's turned off on this iPhone.
    public static func plays(reduceMotion: Bool) -> Bool {
        !reduceMotion && UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }
    public static let settingKey = "opening"

    static let blue = Color(red: 0.16471, green: 0.36863, blue: 0.96078)
    static let warp = Color(red: 0.796, green: 0.851, blue: 1)
    static let agent = Color(red: 1, green: 0.478, blue: 0.180)

    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
    /// Laying a thread: fast out of the gate, settling in.
    static func out(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
    /// The shed: eases out of the mark and into the app.
    static func inOut(_ x: Double) -> Double { let x = clamp(x); return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }
}

/// The curtain at `t` seconds into the opening.
public struct OpeningCurtain: View {
    let t: Double

    public init(t: Double) { self.t = t }

    // The mark's threads, in points around its centre: 34 apart, 24 thick, 116 long (the icon's proportions).
    static let gap = 34.0, thick = 24.0, half = 46.0
    /// Each thread: which way it runs, its offset from the centre, when it starts and how long it takes to lay.
    struct Thread { let vertical: Bool; let offset: Double; let color: Color; let at: Double; let length: Double; let reverse: Bool }
    static let threads: [Thread] = [
        .init(vertical: true, offset: 0, color: Opening.warp, at: 0.15, length: 0.4, reverse: false),
        .init(vertical: true, offset: -gap, color: Opening.warp, at: 0.23, length: 0.4, reverse: false),
        .init(vertical: true, offset: gap, color: Opening.warp, at: 0.31, length: 0.4, reverse: false),
        .init(vertical: false, offset: -gap, color: .white, at: 0.5, length: 0.3, reverse: false),
        .init(vertical: false, offset: gap, color: .white, at: 0.6, length: 0.3, reverse: true),
        .init(vertical: false, offset: 0, color: Opening.agent, at: 0.8, length: 0.3, reverse: false),
    ]

    public var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let c = CGPoint(x: size.width / 2, y: (size.height * 0.45).rounded())
            let s = Opening.inOut((t - Opening.parts) / 0.7)
            ZStack(alignment: .topLeading) {
                half(size: size, centre: c, top: true)
                    .offset(y: -(c.y + 20) * s)
                half(size: size, centre: c, top: false)
                    .offset(y: (size.height - c.y + 20) * s)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// One half of the cloth, split along the orange weft: the same drawing, clipped.
    private func half(size: CGSize, centre c: CGPoint, top: Bool) -> some View {
        let local = t - Opening.lead
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in Self.draw(&ctx, size: size, centre: c, t: local) }
            if !top { byline(local).position(x: c.x, y: c.y + 98) }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(Rectangle().path(in: top
            ? CGRect(x: 0, y: 0, width: size.width, height: c.y)
            : CGRect(x: 0, y: c.y, width: size.width, height: size.height - c.y)))
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, centre c: CGPoint, t: Double) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Opening.blue))

        // The icon's blueprint grid, edge to edge, the mark's centre in the middle of a cell.
        let pitch = gap / 1.5
        var grid = Path()
        var x = c.x + pitch / 2 - (((c.x + pitch / 2) / pitch).rounded(.down)) * pitch
        while x < size.width { grid.addRect(CGRect(x: x, y: 0, width: 1, height: size.height)); x += pitch }
        var y = c.y + pitch / 2 - (((c.y + pitch / 2) / pitch).rounded(.down)) * pitch
        while y < size.height { grid.addRect(CGRect(x: 0, y: y, width: size.width, height: 1)); y += pitch }
        ctx.fill(grid, with: .color(.white.opacity(0.2 * Opening.clamp(t / 0.3))))

        let stroke = StrokeStyle(lineWidth: thick, lineCap: .round)
        // The orange, run out to the full width before the cloth parts.
        if t >= 1.7 {
            let run = Opening.out((t - 1.7) / 0.25)
            let reach = (half + thick / 2) + (size.width / 2 + 20 - half - thick / 2) * run
            var p = Path()
            p.move(to: CGPoint(x: c.x - reach, y: c.y)); p.addLine(to: CGPoint(x: c.x + reach, y: c.y))
            ctx.stroke(p, with: .color(Opening.agent), lineWidth: thick)
        }

        // The mark, with a small settle as the orange lands.
        var mark = ctx
        let settle = Opening.clamp((t - 1.1) / 0.45)
        if settle > 0, settle < 1 {
            let k = 1 + 0.04 * sin(.pi * min(1, settle / 0.7))
            mark.translateBy(x: c.x, y: c.y)
            mark.scaleBy(x: k, y: k)
            mark.translateBy(x: -c.x, y: -c.y)
        }
        // Each thread as far as it's been laid.
        let laid: [Path?] = threads.map { th in
            let p = Opening.out((t - th.at) / th.length)
            guard p > 0 else { return nil }
            let from = th.reverse ? half : -half, to = th.reverse ? half - 2 * half * p : -half + 2 * half * p
            var path = Path()
            if th.vertical {
                path.move(to: CGPoint(x: c.x + th.offset, y: c.y + from)); path.addLine(to: CGPoint(x: c.x + th.offset, y: c.y + to))
            } else {
                path.move(to: CGPoint(x: c.x + from, y: c.y + th.offset)); path.addLine(to: CGPoint(x: c.x + to, y: c.y + th.offset))
            }
            return path
        }
        for (th, path) in zip(threads, laid) { if let path { mark.stroke(path, with: .color(th.color), style: stroke) } }
        // Woven as it's laid: where a warp lies over a weft ((warp + weft) even), the warp is drawn back over just
        // the part of the weft laid so far, so the weft's tip slides under it the moment it gets there.
        for i in 0..<3 {
            for j in 0..<3 where (i + j) % 2 == 0 {
                guard let weft = laid[[3, 5, 4][j]], let warp = laid[[1, 0, 2][i]] else { continue }
                let wx = Double(i - 1) * gap, wy = Double(j - 1) * gap
                var over = mark
                // A point wider than the threads, so no fringe of the weft's tip shows round the warp's edge; the
                // square keeps it to the crossing.
                let wide = StrokeStyle(lineWidth: thick + 2, lineCap: .round)
                over.clip(to: weft.strokedPath(wide))
                over.clip(to: warp.strokedPath(wide))  // and only as far as the warp has come down
                over.fill(Path(CGRect(x: c.x + wx - thick / 2, y: c.y + wy - thick / 2, width: thick, height: thick)), with: .color(Opening.warp))
            }
        }
    }

    /// "A Patel’s Labs App", letter by letter, rising in while the orange is laid; gone as it runs out.
    private func byline(_ t: Double) -> some View {
        let parts: [(String, Bool)] = [("A ", false), ("Patel’s Labs", true), (" App", false)]
        var letters: [(Character, Bool)] = []
        for (text, lab) in parts { for ch in text { letters.append((ch, lab)) } }
        let leave = 1 - Opening.clamp((t - 1.7) / 0.2)
        return HStack(alignment: .lastTextBaseline, spacing: 0) {
            ForEach(Array(letters.enumerated()), id: \.offset) { i, l in
                let p = Opening.out((t - 0.65 - 0.022 * Double(i)) / 0.32)
                Text(String(l.0))
                    .font(.system(size: 14, weight: l.1 ? .heavy : .semibold, design: .rounded))
                    .foregroundStyle(l.1 ? Opening.agent : .white.opacity(0.72))
                    .opacity(p)
                    .offset(y: 7 * (1 - p))
            }
        }
        .opacity(leave)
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
                .sensoryFeedback(.impact(weight: .light), trigger: haptics && t >= Opening.landed)
                .sensoryFeedback(.impact(weight: .medium), trigger: haptics && t >= Opening.parts)
        }
        .task {
            start = .now
            try? await Task.sleep(for: .seconds(Opening.end))
            done()
        }
    }
}
