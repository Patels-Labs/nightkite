// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// The icon's kite, in three dimensions: four panels of cloth over a bowed frame, lit from the upper left, with a
/// twisting two-coloured ribbon. Its measures are the icon's 1024 canvas (`scripts/icon/kite.mjs` draws the icon with
/// the same numbers); `size` scales them to points.
public struct Kite: Sendable {
    /// Where the frame's crossing sits, roughly its middle.
    public var x = 0.0, y = 0.0, size = 1.0
    /// Its turn in the plane, then about its spine and its cross spar (radians).
    public var turn = 0.0, yaw = 0.0, pitch = 0.0
    /// How full of wind the cloth is; its flutter's clock and reach.
    public var puff = 1.0, time = 0.0, flutter = 0.0
    /// How far round the ribbon has twisted (radians).
    public var twist = 0.0
    /// The ribbon, from the kite's foot to its end.
    public var tail: [CGPoint] = []

    public init() {}

    /// The kite as the icon has it, for an icon `unit` points to its 1024 canvas's one, centred on `centre`.
    public static func icon(at centre: CGPoint, unit: Double) -> Kite {
        var k = Kite()
        (k.x, k.y, k.size) = (centre.x + 88 * unit, centre.y - 97 * unit, 1.2 * unit)
        (k.turn, k.yaw, k.pitch, k.time, k.flutter) = (0.56, 0.34, -0.15, 0.4, 0.35)
        let foot = CGPoint(x: (k.foot.x - centre.x) / unit + 512, y: (k.foot.y - centre.y) / unit + 512)
        let curl: [[(Double, Double)]] = [
            [(foot.x, foot.y), (350, 760), (420, 900), (250, 850)], [(250, 850), (90, 800), (70, 620), (190, 600)], [(190, 600), (290, 585), (290, 720), (190, 720)],
        ]
        k.tail = (0..<30).map { i in
            let f = Double(i) / 29 * 3, g = min(2, Int(f)), t = f - Double(g), u = 1 - t, c = curl[g]
            func at(_ p: KeyPath<(Double, Double), Double>) -> Double {
                u * u * u * c[0][keyPath: p] + 3 * u * u * t * c[1][keyPath: p] + 3 * u * t * t * c[2][keyPath: p] + t * t * t * c[3][keyPath: p]
            }
            return CGPoint(x: centre.x + (at(\.0) - 512) * unit, y: centre.y + (at(\.1) - 512) * unit)
        }
        return k
    }

    /// Part way (`w`, 0 to 1) from this pose to another, turning the short way round.
    public func eased(to b: Kite, by w: Double) -> Kite {
        func mix(_ p: KeyPath<Kite, Double>) -> Double { self[keyPath: p] + (b[keyPath: p] - self[keyPath: p]) * w }
        func round(_ p: KeyPath<Kite, Double>) -> Double { self[keyPath: p] + (b[keyPath: p] - self[keyPath: p]).remainder(dividingBy: 2 * .pi) * w }
        var k = Kite()
        (k.x, k.y, k.size, k.yaw, k.pitch) = (mix(\.x), mix(\.y), mix(\.size), mix(\.yaw), mix(\.pitch))
        (k.puff, k.flutter, k.turn, k.twist) = (mix(\.puff), mix(\.flutter), round(\.turn), round(\.twist))
        k.time = w < 1 ? time : b.time  // the flutter's clock runs on, its reach dying away, until it's there
        k.tail = zip(tail, b.tail).map { CGPoint(x: $0.x + ($1.x - $0.x) * w, y: $0.y + ($1.y - $0.y) * w) }
        return k
    }

    typealias V3 = SIMD3<Double>

    private func sway(_ phase: Double, _ amount: Double) -> Double { sin(time * 10 + phase) * flutter * amount }

    private var corners: (top: V3, right: V3, bottom: V3, left: V3, cross: V3) {
        (V3(0, -285, -10),
         V3(232, -80 + sway(1.4, 8), -70 + sway(1.4, 26)),
         V3(sway(2.2, 10), 335, -30 + sway(2.2, 20)),
         V3(-232, -80 + sway(0, 8), -70 + sway(0, 26)),
         V3(0, -80, 62 * puff))
    }

    private func rotated(_ p: V3) -> V3 {
        let x = p.x * cos(yaw) + p.z * sin(yaw), z = -p.x * sin(yaw) + p.z * cos(yaw)
        return V3(x, p.y * cos(pitch) - z * sin(pitch), p.y * sin(pitch) + z * cos(pitch))
    }

    private func placed(_ p: V3) -> CGPoint {
        let r = rotated(p), f = 1500 / (1500 - r.z) * size
        return CGPoint(x: x + (r.x * cos(turn) - r.y * sin(turn)) * f, y: y + (r.x * sin(turn) + r.y * cos(turn)) * f)
    }

    /// Where the ribbon is tied.
    var foot: CGPoint { placed(corners.bottom) }

    struct Panel { var path: Path; var from, to: CGPoint; var colors: [Color] }

    func cloth() -> (panels: [Panel], spars: Path) {
        let c = corners
        // Free edges bow in between the spars and ripple; spars and spine belly out with the wind.
        func edge(_ a: V3, _ b: V3, _ pull: Double, _ phase: Double) -> CGPoint {
            let m = (a + b) / 2
            return placed(V3(m.x + (c.cross.x - m.x) * pull, m.y + (c.cross.y - m.y) * pull + sway(phase, 9), m.z + 40 * puff + sway(phase, 30)))
        }
        func spar(_ b: V3, _ z: Double) -> CGPoint { placed((c.cross + b) / 2 + V3(0, 0, z * puff)) }
        let o = placed(c.cross), top = placed(c.top), right = placed(c.right), bottom = placed(c.bottom), left = placed(c.left)
        let toTop = spar(c.top, 18), toRight = spar(c.right, 30), toBottom = spar(c.bottom, 46), toLeft = spar(c.left, 30)

        func panel(_ a: V3, _ b: V3, _ pa: CGPoint, _ pb: CGPoint, _ edge: CGPoint, _ ca: CGPoint, _ cb: CGPoint, _ base: Double) -> Panel {
            let l = base + (light(c.cross, a, b) - 0.6) * 0.6
            var p = Path()
            p.move(to: o)
            p.addQuadCurve(to: pa, control: ca)
            p.addQuadCurve(to: pb, control: edge)
            p.addQuadCurve(to: o, control: cb)
            p.closeSubpath()
            return Panel(path: p, from: o, to: edge, colors: [Self.warm(l + 0.2), Self.warm(l), Self.warm(l - 0.16)])
        }
        let panels = [
            panel(c.left, c.top, left, top, edge(c.left, c.top, 0.13, 4), toLeft, toTop, 0.92),
            panel(c.top, c.right, top, right, edge(c.top, c.right, 0.13, 0.7), toTop, toRight, 0.74),
            panel(c.right, c.bottom, right, bottom, edge(c.right, c.bottom, 0.17, 2), toRight, toBottom, 0.34),
            panel(c.bottom, c.left, bottom, left, edge(c.bottom, c.left, 0.17, 3.1), toBottom, toLeft, 0.56),
        ]
        var spars = Path()
        spars.move(to: top)
        spars.addQuadCurve(to: o, control: toTop)
        spars.addQuadCurve(to: bottom, control: toBottom)
        spars.move(to: left)
        spars.addQuadCurve(to: o, control: toLeft)
        spars.addQuadCurve(to: right, control: toRight)
        return (panels, spars)
    }

    /// How squarely a panel faces the light.
    private func light(_ o: V3, _ a: V3, _ b: V3) -> Double {
        let p = rotated(o), e = rotated(a) - p, f = rotated(b) - p
        var n = V3(e.y * f.z - e.z * f.y, e.z * f.x - e.x * f.z, e.x * f.y - e.y * f.x)
        let m = (n * n).sum().squareRoot()
        guard m > 0 else { return 0.6 }
        n /= n.z < 0 ? -m : m
        let r = V3(n.x * cos(turn) - n.y * sin(turn), n.x * sin(turn) + n.y * cos(turn), n.z)
        return (r * V3(-0.4511, -0.6215, 0.6415)).sum()
    }

    private static let ramp: [V3] = [V3(168, 30, 90), V3(217, 51, 80), V3(245, 85, 58), V3(255, 127, 50), V3(255, 176, 62), V3(255, 223, 126)]
    /// The cloth's colour from shade (deep red) to light (pale yellow).
    static func warm(_ k: Double) -> Color {
        let f = min(1, max(0, k)) * Double(ramp.count - 1), i = min(ramp.count - 2, Int(f))
        let c = (ramp[i] + (ramp[i + 1] - ramp[i]) * (f - Double(i))) / 255
        return Color(red: c.x, green: c.y, blue: c.z)
    }

    /// The ribbon's two sides, as it turns: where it shows its front, and where its back.
    func ribbon() -> (front: Path, back: Path) {
        var front = Path(), back = Path()
        guard tail.count > 2 else { return (front, back) }
        // Rounded between the points: Catmull-Rom, four steps each.
        var pts: [CGPoint] = []
        for i in 0..<tail.count - 1 {
            let a = tail[max(0, i - 1)], b = tail[i], c = tail[i + 1], d = tail[min(tail.count - 1, i + 2)]
            for j in 0..<4 {
                let t = Double(j) / 4, t2 = t * t, t3 = t2 * t
                func mix(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
                    0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (3 * b - a - 3 * c + d) * t3)
                }
                pts.append(CGPoint(x: mix(a.x, b.x, c.x, d.x), y: mix(a.y, b.y, c.y, d.y)))
            }
        }
        pts.append(tail[tail.count - 1])
        let n = pts.count - 1
        let cuts = pts.indices.map { i -> (front: Bool, left: CGPoint, right: CGPoint) in
            let a = pts[max(0, i - 1)], b = pts[min(n, i + 1)], u = Double(i) / Double(n)
            let dx = b.x - a.x, dy = b.y - a.y, m = max(hypot(dx, dy), 0.0001), face = cos(0.5 + u * 10.5 - twist)
            let h = 36 * size * (1 - 0.45 * u) * min(1, 0.3 + u * 9) * (abs(face) * 0.86 + 0.14)
            return (face >= 0, CGPoint(x: pts[i].x - dy / m * h, y: pts[i].y + dx / m * h), CGPoint(x: pts[i].x + dy / m * h, y: pts[i].y - dx / m * h))
        }
        var i = 0
        while i < n {
            var j = i + 1
            while j < n, cuts[j].front == cuts[i].front { j += 1 }
            var side = Path()
            side.addLines(cuts[i...j].map(\.left) + cuts[i...j].reversed().map(\.right))
            side.closeSubpath()
            if cuts[i].front { front.addPath(side) } else { back.addPath(side) }
            i = j
        }
        return (front, back)
    }

    public func draw(in ctx: inout GraphicsContext) {
        let sides = ribbon(), (panels, spars) = cloth()
        ctx.fill(sides.back, with: .color(Color(red: 0.788, green: 0.173, blue: 0.337)))
        ctx.fill(sides.front, with: .color(Color(red: 1, green: 0.541, blue: 0.235)))
        for p in panels {
            let fill = GraphicsContext.Shading.linearGradient(Gradient(stops: [.init(color: p.colors[0], location: 0), .init(color: p.colors[1], location: 0.55), .init(color: p.colors[2], location: 1)]), startPoint: p.from, endPoint: p.to)
            ctx.fill(p.path, with: fill)
            ctx.stroke(p.path, with: fill, style: StrokeStyle(lineWidth: 13 * size, lineJoin: .round))
        }
        ctx.stroke(spars, with: .color(Color(red: 1, green: 0.945, blue: 0.788).opacity(0.5)), style: StrokeStyle(lineWidth: 5.4 * size, lineCap: .round))
    }
}
