// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins

// render <walkthrough|opening> <take.mov> <cursor.log> <out.mov> <icon.png>
// The screen under the menu bar, as recorded. walkthrough: with a drawn cursor, captions and an end card. opening: the
// kite's flight into the welcome, nothing added. Both are timed by the steps in the log; prints "cut <start> <end>
// <end card> <welcome>" (seconds of the take) for the sound.
// Memory-safe: one frame alive at a time (autoreleasepool), no cached intermediates, and it stops itself past 2.5 GB.
let args = CommandLine.arguments
let walkthrough = args[1] == "walkthrough"
let src = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[4])
let W = 2560, H = 1600
let fps = 60.0
let SW = 3360.0, SH = 2100.0 // source px; 2 px per point

func footprintMB() -> Double {
    var info = task_vm_info_data_t(); var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

// MARK: cursor log
struct Sample { let t, x, y: Double }
var moves: [Sample] = [], downs: [Double] = [], steps: [String: Double] = [:]
for line in try! String(contentsOfFile: args[3], encoding: .utf8).split(separator: "\n") {
    let f = line.split(separator: " ")
    let s = Sample(t: Double(f[0])!, x: Double(f[1])!, y: Double(f[2])!)
    if f[3] == "down" { downs.append(s.t) }
    if f[3].hasPrefix("step:") { steps[String(f[3].dropFirst(5))] = s.t }
    moves.append(s)
}
func cursorAt(_ t: Double) -> CGPoint {
    var lo = 0, hi = moves.count - 1
    if t <= moves[0].t { return CGPoint(x: moves[0].x, y: moves[0].y) }
    if t >= moves[hi].t { return CGPoint(x: moves[hi].x, y: moves[hi].y) }
    while hi - lo > 1 { let m = (lo + hi) / 2; if moves[m].t <= t { lo = m } else { hi = m } }
    let a = moves[lo], b = moves[hi], u = (t - a.t) / max(b.t - a.t, 1e-6)
    return CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
}

// MARK: easing
func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
func ease(_ x: Double) -> Double { let t = clamp(x); return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
func easeOut(_ x: Double) -> Double { let t = clamp(x); return 1 - pow(1 - t, 3) }

// MARK: images
func cgImage(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CIImage {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(ctx)
    return CIImage(cgImage: ctx.makeImage()!)
}
// macOS-style arrow, drawn at 8x; hotspot is the tip.
let arrowScale = 8.0, pad = 6.0 * arrowScale
let arrowPts: [(Double, Double)] = [(0, 0), (0, 17), (4.2, 13.1), (7, 19.3), (9.7, 18.1), (6.9, 12), (12.3, 12)]
let arrowW = Int(12.3 * arrowScale + 2 * pad), arrowH = Int(19.3 * arrowScale + 2 * pad)
let arrow = cgImage(arrowW, arrowH) { c in
    let path = CGMutablePath()
    for (i, p) in arrowPts.enumerated() {
        let q = CGPoint(x: pad + p.0 * arrowScale, y: Double(arrowH) - pad - p.1 * arrowScale)
        i == 0 ? path.move(to: q) : path.addLine(to: q)
    }
    path.closeSubpath()
    c.setShadow(offset: CGSize(width: 0, height: -1.2 * arrowScale), blur: 3 * arrowScale, color: CGColor(gray: 0, alpha: 0.45))
    c.setLineJoin(.round)
    c.addPath(path); c.setStrokeColor(.white); c.setLineWidth(2.6 * arrowScale); c.strokePath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    c.addPath(path); c.setFillColor(CGColor(gray: 0.04, alpha: 1)); c.fillPath()
}
func cursorImage(at p: CGPoint, height h: Double) -> CIImage {
    let s = h / (19.3 * arrowScale)
    return arrow.transformed(by: CGAffineTransform(translationX: -pad, y: -(Double(arrowH) - pad)).concatenating(.init(scaleX: s, y: s)).concatenating(.init(translationX: p.x, y: p.y)))
}
// One ring, drawn once; scaled per frame.
let ringBase = cgImage(256, 256) { c in
    c.setStrokeColor(.white); c.setLineWidth(8); c.strokeEllipse(in: CGRect(x: 8, y: 8, width: 240, height: 240))
    c.setFillColor(CGColor(gray: 1, alpha: 0.18)); c.fillEllipse(in: CGRect(x: 8, y: 8, width: 240, height: 240))
}
func ring(at p: CGPoint, radius r: Double, alpha a: Double) -> CIImage {
    let s = r / 120
    return fade(ringBase.transformed(by: CGAffineTransform(translationX: -128, y: -128).concatenating(.init(scaleX: s, y: s)).concatenating(.init(translationX: p.x, y: p.y))), a)
}
func text(_ s: String, size: Double, weight: NSFont.Weight, alpha: Double = 1) -> CIImage {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let shadow = NSShadow(); shadow.shadowBlurRadius = size * 0.22; shadow.shadowColor = NSColor(white: 0, alpha: 0.5); shadow.shadowOffset = NSSize(width: 0, height: -size * 0.04)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: alpha), .kern: -size * 0.02]
    let str = NSAttributedString(string: s, attributes: attrs.merging([.shadow: shadow]) { $1 })
    let wide = NSShadow(); wide.shadowBlurRadius = size * 1.1; wide.shadowColor = NSColor(white: 0, alpha: 0.45); wide.shadowOffset = NSSize(width: 0, height: -size * 0.12)
    let glow = NSAttributedString(string: s, attributes: attrs.merging([.shadow: wide]) { $1 })
    let b = str.boundingRect(with: NSSize(width: 4000, height: 1000), options: [.usesLineFragmentOrigin])
    let w = Int(ceil(b.width + size * 4)), h = Int(ceil(b.height + size * 4))
    return cgImage(w, h) { c in
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        glow.draw(in: CGRect(x: size * 2, y: size * 2, width: b.width, height: b.height))
        str.draw(in: CGRect(x: size * 2, y: size * 2, width: b.width, height: b.height))
        NSGraphicsContext.restoreGraphicsState()
    }
}
func fade(_ i: CIImage, _ a: Double) -> CIImage { a >= 1 ? i : i.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)]) }

func step(_ n: String) -> Double { steps[n]! }
let endAt = step("end") - 0.2
let t0 = step("opening") - 0.3, t1 = walkthrough ? endAt + 5.5 : step("hello") + 2.2
print("cut \(t0) \(t1) \(endAt) \(step("hello"))")

// MARK: end card
let full = CGRect(x: 0, y: 0, width: W, height: H)
let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])
/// Bakes a static image to a bitmap once, so it isn't re-filtered every frame.
func baked(_ i: CIImage, _ r: CGRect) -> CIImage { CIImage(cgImage: ctx.createCGImage(i, from: r)!).transformed(by: .init(translationX: r.minX, y: r.minY)) }
// Night sky to an ember horizon, as the welcome's, darker.
let backdrop: CIImage = {
    let base = CIFilter.linearGradient()
    base.point0 = CGPoint(x: 0, y: Double(H)); base.point1 = CGPoint(x: 0, y: 0)
    base.color0 = CIColor(red: 0.03, green: 0.04, blue: 0.10); base.color1 = CIColor(red: 0.10, green: 0.06, blue: 0.10)
    let glow = CIFilter.radialGradient()
    glow.center = CGPoint(x: Double(W) * 0.5, y: -Double(H) * 0.15); glow.radius0 = 0; glow.radius1 = Float(Double(W) * 0.75)
    glow.color0 = CIColor(red: 0.85, green: 0.42, blue: 0.22, alpha: 0.55); glow.color1 = CIColor(red: 0.85, green: 0.42, blue: 0.22, alpha: 0)
    let blue = CIFilter.radialGradient()
    blue.center = CGPoint(x: Double(W) * 0.12, y: Double(H) * 1.05); blue.radius0 = 0; blue.radius1 = Float(Double(W) * 0.6)
    blue.color0 = CIColor(red: 0.18, green: 0.26, blue: 0.75, alpha: 0.45); blue.color1 = CIColor(red: 0.18, green: 0.26, blue: 0.75, alpha: 0)
    return blue.outputImage!.cropped(to: full).composited(over: glow.outputImage!.cropped(to: full).composited(over: base.outputImage!.cropped(to: full)))
}()
let background = baked(backdrop, full)
let iconImage = CIImage(contentsOf: URL(fileURLWithPath: args[5]))!

// MARK: captions
/// Each from just after its page comes to just before the next.
let captions: [(Double, Double, String)] = walkthrough ? [
    ("hello", "bring", "Meet Nightkite"), ("bring", "keys", "Bring the projects you already have"), ("keys", "agents", "Keys you already know"),
    ("agents", "look", "Runs the agents you already use"), ("look", "start", "Make it yours"), ("start", "panel", "Pick a folder"), ("panel", "app", "Or open any other"),
].map { (step($0.0) + 0.35, step($0.1) - 0.15, $0.2) } : []
let captionImages = captions.map { text($0.2, size: 64, weight: .semibold) }
let endTitle = text("Nightkite", size: 120, weight: .bold)
let endLine = text("Claude Code and Codex, in every folder.", size: 44, weight: .medium, alpha: 0.7)

// MARK: frame
func cursorLayer(_ t: Double, map: (CGPoint) -> CGPoint, height h: Double, ringScale: Double) -> CIImage {
    var img = CIImage.empty()
    let vis = clamp((t - step("hello") - 2.2) / 0.35) // in as it starts moving, not parked outside the window
    guard vis > 0 else { return img }
    let p = map(cursorAt(t))
    for d in downs where t >= d && t < d + 0.45 {
        let u = (t - d) / 0.42
        img = ring(at: p, radius: (14 + 34 * easeOut(u)) * ringScale, alpha: 0.55 * (1 - easeOut(u))).composited(over: img)
    }
    var dip = 1.0
    for d in downs where t >= d && t < d + 0.25 {
        let u = t - d
        dip = u < 0.08 ? 1 - 0.15 * easeOut(u / 0.08) : 0.85 + 0.15 * easeOut((u - 0.08) / 0.15)
    }
    return fade(cursorImage(at: p, height: h * dip), vis).composited(over: img)
}

func frame(_ s: CIImage, _ t: Double) -> CIImage {
    // The screen under the menu bar, its sides trimmed to keep the frame's shape.
    let barPx = 74.0, srcH = SH - barPx, srcW = srcH * Double(W) / Double(H), x0 = (SW - srcW) / 2, sc = Double(W) / srcW
    var img = s.cropped(to: CGRect(x: x0, y: 0, width: srcW, height: srcH))
        .transformed(by: CGAffineTransform(translationX: -x0, y: 0).concatenating(.init(scaleX: sc, y: sc))).cropped(to: full)
    guard walkthrough else {
        let out = clamp((t1 - t) / 0.6)
        return fade(img, out).composited(over: CIImage(color: .black).cropped(to: full))
    }
    img = cursorLayer(t, map: { CGPoint(x: ($0.x * 2 - x0) * sc, y: Double(H) - ($0.y * 2 - barPx) * sc) }, height: 19.3 * 2 * sc * 1.35, ringScale: 1.0)
        .composited(over: img).cropped(to: full)
    for (i, cap) in captions.enumerated() where t > cap.0 && t < cap.1 + 0.3 {
        let a = easeOut((t - cap.0) / 0.4) * (1 - clamp((t - cap.1) / 0.25))
        let im = captionImages[i]
        img = fade(im.transformed(by: .init(translationX: (Double(W) - im.extent.width) / 2, y: 300 - im.extent.height / 2 - 12 * (1 - easeOut((t - cap.0) / 0.4)))), a).composited(over: img)
    }
    if t > endAt {
        let u = clamp((t - endAt) / 0.9)
        var card = background
        let iconSize = 300.0, ia = easeOut((t - endAt - 0.3) / 0.7), isc = (0.94 + 0.06 * ia) * iconSize / iconImage.extent.width
        let icon = iconImage.transformed(by: CGAffineTransform(translationX: -iconImage.extent.width / 2, y: -iconImage.extent.height / 2).concatenating(.init(scaleX: isc, y: isc)).concatenating(.init(translationX: Double(W) / 2, y: Double(H) / 2 + 140)))
        card = fade(icon, ia).composited(over: card)
        let ta = easeOut((t - endAt - 0.6) / 0.6)
        card = fade(endTitle.transformed(by: .init(translationX: (Double(W) - endTitle.extent.width) / 2, y: Double(H) / 2 - 90 - endTitle.extent.height / 2 - 10 * (1 - ta))), ta).composited(over: card)
        let la = easeOut((t - endAt - 0.85) / 0.6)
        card = fade(endLine.transformed(by: .init(translationX: (Double(W) - endLine.extent.width) / 2, y: Double(H) / 2 - 190 - endLine.extent.height / 2 - 10 * (1 - la))), la).composited(over: card)
        img = fade(card.cropped(to: full), u).composited(over: img)
    }
    return img.cropped(to: full)
}

// MARK: pipeline
let asset = AVURLAsset(url: src)
let sem = DispatchSemaphore(value: 0)
var track: AVAssetTrack!
Task { track = try! await asset.loadTracks(withMediaType: .video).first!; sem.signal() }
sem.wait()
let reader = try! AVAssetReader(asset: asset)
reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, t0 - 0.5), preferredTimescale: 600), end: CMTime(seconds: t1 + 0.5, preferredTimescale: 600))
let ro = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
ro.alwaysCopiesSampleData = false
reader.add(ro); reader.startReading()

try? FileManager.default.removeItem(at: out)
let writer = try! AVAssetWriter(outputURL: out, fileType: .mov)
let wi = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoExpectedSourceFrameRateKey: 60],
    AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
])
wi.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: wi, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H])
writer.add(wi); writer.startWriting(); writer.startSession(atSourceTime: .zero)
let cs = CGColorSpace(name: CGColorSpace.sRGB)!

var current: CVPixelBuffer?, next: CMSampleBuffer? = ro.copyNextSampleBuffer()
let n = Int((t1 - t0) * fps)
for i in 0..<n {
    autoreleasepool {
        let t = t0 + Double(i) / fps
        while let nb = next, CMSampleBufferGetPresentationTimeStamp(nb).seconds <= t {
            if let pb = CMSampleBufferGetImageBuffer(nb) { current = pb }
            next = ro.copyNextSampleBuffer()
        }
        guard let pbIn = current else { return }
        while !wi.isReadyForMoreMediaData { usleep(2000) }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
        ctx.render(frame(CIImage(cvPixelBuffer: pbIn), t), to: pb!, bounds: full, colorSpace: cs)
        adaptor.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 60))
    }
    if i % 60 == 0 {
        let mb = footprintMB()
        print("frame \(i)/\(n) \(Int(mb)) MB"); fflush(stdout)
        if mb > 2500 { print("stopping: memory over 2.5 GB"); exit(2) }
    }
}
wi.markAsFinished()
writer.finishWriting { sem.signal() }
sem.wait()
print("wrote \(out.path) \(writer.status.rawValue) \(writer.error.map { "\($0)" } ?? "")")
