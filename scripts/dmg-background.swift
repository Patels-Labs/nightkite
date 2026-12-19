// SPDX-License-Identifier: Apache-2.0
// Draws the disk image's window: the orange thread runs out of Nightkite's icon, weaves through three warps as it does in
// the icon, and arrives at Applications.  swift scripts/dmg-background.swift → Resources/dmg/background.tiff (1x and 2x)
// The icons' places are in Resources/dmg/DS_Store, which scripts/dmg-layout.py writes: keep the two in step.
import AppKit

let size = CGSize(width: 660, height: 420)
let app = CGPoint(x: 170, y: 190), folder = CGPoint(x: 490, y: 190)  // the icons' centres, 128 pt, from the top left
let blue = NSColor(srgbRed: 0.16471, green: 0.36863, blue: 0.96078, alpha: 1)
let orange = NSColor(srgbRed: 1, green: 0.47843, blue: 0.18039, alpha: 1)
let thick: CGFloat = 14.7  // the icon's own threads at 128 pt

func line(_ points: [CGPoint], _ color: NSColor, round: Bool = true) {
    let p = NSBezierPath()
    p.move(to: points[0])
    points.dropFirst().forEach { p.line(to: $0) }
    p.lineWidth = thick
    p.lineCapStyle = round ? .round : .butt
    p.lineJoinStyle = .round
    color.setStroke()
    p.stroke()
}

func shadowed(_ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow()
    s.shadowColor = NSColor(srgbRed: 0.05, green: 0.12, blue: 0.4, alpha: 0.28)
    s.shadowBlurRadius = 5
    s.shadowOffset = NSSize(width: 0, height: -2)
    s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func draw() {
    // Pale, whatever the Mac's appearance: Finder writes the icons' names in black over a picture.
    NSGradient(colors: [NSColor(srgbRed: 0.965, green: 0.975, blue: 1, alpha: 1), NSColor(srgbRed: 0.87, green: 0.91, blue: 1, alpha: 1)])!
        .draw(in: CGRect(origin: .zero, size: size), angle: 90)
    // The icon's blueprint grid.
    blue.withAlphaComponent(0.07).setFill()
    for x in stride(from: CGFloat(6), to: size.width, by: 18) { CGRect(x: x, y: 0, width: 1, height: size.height).fill() }
    for y in stride(from: CGFloat(10), to: size.height, by: 18) { CGRect(x: 0, y: y, width: size.width, height: 1).fill() }

    let mid = (app.x + folder.x) / 2, gap: CGFloat = 36, y = app.y
    let warps = [mid - gap, mid, mid + gap].map { [CGPoint(x: $0, y: -thick), CGPoint(x: $0, y: 292)] }
    let tip = folder.x - 80
    warps.forEach { w in shadowed { line(w, blue) } }
    // From under the icon, so it comes out of the icon's own orange thread.
    shadowed {
        line([CGPoint(x: app.x, y: y), CGPoint(x: tip, y: y)], orange)
        line([CGPoint(x: tip - 13, y: y - 13), CGPoint(x: tip, y: y), CGPoint(x: tip - 13, y: y + 13)], orange)
    }
    // Under the middle warp, over the outer two, as in the icon.
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: CGRect(x: mid - 30, y: y - thick / 2 - 0.5, width: 60, height: thick + 1)).addClip()
    shadowed { line(warps[1], blue) }
    NSGraphicsContext.restoreGraphicsState()

    let words = NSAttributedString(string: "Drag Nightkite to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor(srgbRed: 0.1, green: 0.17, blue: 0.38, alpha: 1),
    ])
    words.draw(at: CGPoint(x: (size.width - words.size().width) / 2, y: 346))
}

let image = NSImage(size: size)
for scale in [1, 2] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    let base = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    base.translateBy(x: 0, y: size.height)
    base.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: base, flipped: true)
    draw()
    NSGraphicsContext.current = nil
    image.addRepresentation(rep.retagging(with: .sRGB) ?? rep)
}
let out = CommandLine.arguments.dropFirst().first ?? "Resources/dmg/background.tiff"
try image.tiffRepresentation(using: .lzw, factor: 0)!.write(to: URL(fileURLWithPath: out))
