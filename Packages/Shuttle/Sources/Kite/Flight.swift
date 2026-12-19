// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A kite's flight, worked out once from fixed numbers: tugged from place to place on a spring, in gusts, so it
/// overshoots, banks and trails its ribbon by itself. Any moment can then be drawn, and it's the same every time.
public struct Flight: Sendable {
    /// From `at` seconds the string pulls it to `x`, `y` at `size`; `pull` is how hard.
    public struct Tug: Sendable {
        var at, x, y, size, pull: Double
        public init(at: Double, x: Double, y: Double, size: Double, pull: Double) {
            (self.at, self.x, self.y, self.size, self.pull) = (at, x, y, size, pull)
        }
    }

    /// Which way it points as it sets off, and at rest; the rest is the icon's pose.
    public struct Wind: Sendable {
        var start, rest, gust: Double
        /// The gusts die down between these times.
        var calm: ClosedRange<Double>
        /// What carries the ribbon, and the length of one of its links.
        var x, y, link: Double
        public init(start: Double, rest: Double, gust: Double, calm: ClosedRange<Double>, x: Double, y: Double, link: Double) {
            (self.start, self.rest, self.gust, self.calm, self.x, self.y, self.link) = (start, rest, gust, calm, x, y, link)
        }
    }

    static let steps = 240.0, kept = 120.0
    private var frames: [Kite] = []

    public init(_ tugs: [Tug], until end: Double, wind: Wind) {
        precondition(!tugs.isEmpty && end > 0.05)
        func gust(_ t: Double, _ s: Double) -> Double { sin(t * 1.9 + s) * 0.5 + sin(t * 4.3 + s * 2.1) * 0.3 + sin(t * 7.7 + s * 0.7) * 0.2 }
        /// The same angle, the way round that's nearest `to`.
        func near(_ a: Double, to: Double) -> Double { a - 2 * .pi * ((a - to) / (2 * .pi)).rounded() }
        let h = 1 / Self.steps, links = 30
        var k = Kite(), i = 0
        (k.x, k.y, k.size, k.turn) = (tugs[0].x, tugs[0].y, tugs[0].size, wind.start)
        var vx = 0.0, vy = 0.0, vs = 0.0, vturn = 0.0, vyaw = 0.0, vpitch = 0.0
        var tail: [SIMD2<Double>] = [], last: [SIMD2<Double>] = []
        frames.reserveCapacity(Int(end * Self.kept) + 2)

        for n in 0...Int(end * Self.steps) {
            let t = Double(n) * h
            while i < tugs.count - 1, t >= tugs[i + 1].at { i += 1 }
            let to = tugs[i], w = to.pull
            let g = wind.gust * (1 - 0.72 * smoothstep(wind.calm.lowerBound, wind.calm.upperBound, t))
            vx += (w * w * (to.x + g * 26 * gust(t, 1) - k.x) - 1.35 * w * vx) * h
            vy += (w * w * (to.y + g * 20 * gust(t, 4) - k.y) - 1.35 * w * vy) * h
            vs += (w * w * (to.size - k.size) - 1.8 * w * vs) * h
            k.x += vx * h; k.y += vy * h; k.size += vs * h
            // Nose into its travel when it's fast, up into the wind when it's slow.
            let speed = hypot(vx, vy)
            let up = near(wind.rest, to: k.turn) + g * 0.09 * gust(t, 2)
            let want = up + (near(atan2(vx, -vy), to: k.turn) - up) * smoothstep(250, 1300, speed)
            vturn += (150 * (want - k.turn) - 16 * vturn) * h; k.turn += vturn * h
            vyaw += (90 * (min(1.05, max(-1.05, 0.34 - vx / 2600 - vturn * 0.07 + g * 0.2 * gust(t, 5))) - k.yaw) - 13 * vyaw) * h; k.yaw += vyaw * h
            vpitch += (90 * (min(0.8, max(-0.8, -0.12 + vy / 4200 + g * 0.12 * gust(t, 7))) - k.pitch) - 13 * vpitch) * h; k.pitch += vpitch * h
            (k.time, k.twist) = (t, t * 2.2)
            k.puff = 1 + min(0.35, speed / 5000) + 0.14 * g * gust(t * 1.4, 3)
            k.flutter = 0.3 + min(1, speed / 2600) + 0.15 * g

            // The ribbon: a chain with drag, tied at the foot, blown down the wind.
            let foot = SIMD2(Double(k.foot.x), Double(k.foot.y)), link = wind.link * k.size
            if tail.isEmpty { tail = (0..<links).map { foot + SIMD2(-0.5, 0.85) * Double($0) * link }; last = tail }
            for j in 1..<links {
                let u = Double(j) / Double(links), p = tail[j]
                let push = SIMD2(wind.x * k.size * (1 + 0.5 * gust(t * 1.3 - u * 2.4, 2)), wind.y * k.size + 1500 * k.size * u * sin(t * 5.2 - u * 7.5) * g)
                tail[j] = p + (p - last[j]) * 0.982 + push * h * h
                last[j] = p
            }
            tail[0] = foot; last[0] = foot
            for _ in 0..<14 {
                for j in 1..<links {
                    let d = tail[j] - tail[j - 1], m = max((d * d).sum().squareRoot(), 0.0001), e = d * ((m - link) / m)
                    if j == 1 { tail[j] -= e } else { tail[j - 1] += e * 0.5; tail[j] -= e * 0.5 }
                }
            }
            if n % Int(Self.steps / Self.kept) == 0 {
                k.tail = tail.map { CGPoint(x: $0.x, y: $0.y) }
                frames.append(k)
            }
        }
    }

    /// The kite `t` seconds in.
    public func at(_ t: Double) -> Kite {
        let f = min(Double(frames.count - 1), max(0, t * Self.kept)), i = min(frames.count - 2, Int(f)), w = f - Double(i)
        var k = frames[i].eased(to: frames[i + 1], by: w)
        k.time = frames[i].time + (frames[i + 1].time - frames[i].time) * w
        return k
    }
}

public func smoothstep(_ a: Double, _ b: Double, _ t: Double) -> Double {
    let x = min(1, max(0, (t - a) / (b - a)))
    return x * x * (3 - 2 * x)
}
