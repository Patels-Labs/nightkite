// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// The icon's night, for the kite to fly in: stars, a glow that follows it, and two banks of cloud.
public enum Sky {
    public static let near = Color(red: 0.890, green: 0.925, blue: 1), far = Color(red: 0.498, green: 0.651, blue: 1)
    public static let colors = [Color(red: 0.039, green: 0.071, blue: 0.314), Color(red: 0.106, green: 0.231, blue: 0.776), Color(red: 0.357, green: 0.592, blue: 1)]

    public static func stars(_ ctx: inout GraphicsContext, size: CGSize) {
        for (x, y, r) in [(0.12, 0.16, 2.0), (0.3, 0.08, 1.3), (0.83, 0.12, 1.6), (0.92, 0.3, 1.2), (0.07, 0.4, 1.2), (0.2, 0.6, 1.3), (0.88, 0.56, 1.6), (0.56, 0.05, 1.2)] {
            let r = r * size.width / 800 + 0.7
            ctx.fill(Path(ellipseIn: CGRect(x: x * size.width - r, y: y * size.height - r, width: 2 * r, height: 2 * r)), with: .color(.white.opacity(0.8)))
        }
    }

    public static func glow(_ ctx: inout GraphicsContext, at c: CGPoint, radius r: Double) {
        let light = Color(red: 0.663, green: 0.784, blue: 1)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                 with: .radialGradient(Gradient(colors: [light.opacity(0.55), light.opacity(0)]), center: c, startRadius: 0, endRadius: r))
    }

    /// A bank of cloud `width` across, its middle at 0, of `count` puffs about `radius` wide. Joining the puffs takes a
    /// while, so make it once and move it (`translateBy`) as it drifts.
    public static func bank(width: Double, radius: Double, count: Int, phase: Double) -> Path {
        var bank = Path(CGRect(x: -20, y: radius * 0.4, width: width + 40, height: 12 * radius))
        for i in 0..<count {
            let n = Double(i), r = radius * (1 + 0.42 * sin(n * 2.3 + phase))
            let x = -radius + n * (width + 2 * radius) / Double(max(1, count - 1)), y = radius * 0.35 * sin(n * 1.7 + phase)
            bank = bank.union(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)))
        }
        return bank
    }

    public static func clouds(_ ctx: GraphicsContext, _ bank: Path, y: Double, color: Color) {
        var ctx = ctx
        ctx.translateBy(x: 0, y: y)
        ctx.fill(bank, with: .color(color))
    }
}
