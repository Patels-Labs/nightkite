// SPDX-License-Identifier: Apache-2.0
import NightKit
import AppKit
import CoreText
import Shuttle
import Metal
import QuartzCore

/// Matches `Instance` in Terminal.metal (24 bytes).
struct Instance {
    var cell: SIMD2<UInt16>
    var atlas: SIMD2<UInt16> = .zero
    var size: SIMD2<UInt16> = .zero
    var offset: SIMD2<Int16> = .zero
    var fg: SIMD4<UInt8>
    var bg: SIMD4<UInt8>
}

private struct Uniforms {
    var viewport: SIMD2<Float>
    var cellSize: SIMD2<Float>
    var origin: SIMD2<Float>
    var baseline: Float
    var atlasSize: Float
}

/// Draws a `Grid` into a CAMetalLayer: one instanced draw for backgrounds, one for glyphs.
@MainActor
final class Renderer {
    static let fontSize: CGFloat = 13  // `body` / `mono` in the design system

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let backgrounds: MTLRenderPipelineState
    private let glyphs: MTLRenderPipelineState
    private let decorations: MTLRenderPipelineState
    private(set) var scale: CGFloat = 0
    private(set) var cellSize = SIMD2<Float>(1, 1)
    private var baseline: Float = 0
    private var atlas: GlyphAtlas!
    var palette: Palette

    init?(scale: CGFloat, appearance: NSAppearance) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        func pipeline(_ vertex: String, _ fragment: String) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            let c = d.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one
            c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let bg = pipeline("background", "fill"), let fg = pipeline("glyph", "text"), let deco = pipeline("decoration", "fill") else { return nil }
        self.device = device
        self.queue = queue
        backgrounds = bg
        glyphs = fg
        decorations = deco
        palette = Palette(appearance)
        setScale(scale)
    }

    func setScale(_ scale: CGFloat) {
        guard scale != self.scale else { return }
        self.scale = scale
        atlas = GlyphAtlas(device: device, size: Self.fontSize * scale)
        let f = atlas.fonts[0]
        let ascent = CTFontGetAscent(f), height = ascent + CTFontGetDescent(f) + CTFontGetLeading(f)
        cellSize = SIMD2(Float(ceil(atlas.advance)), Float(ceil(height)))
        baseline = Float(ceil(ascent))
    }

    /// Cells that fit in `pixels` after `padding` (px) on every side.
    func gridSize(pixels: CGSize, padding: CGFloat) -> (cols: UInt16, rows: UInt16) {
        let cols = (Float(pixels.width - 2 * padding) / cellSize.x).rounded(.down)
        let rows = (Float(pixels.height - 2 * padding) / cellSize.y).rounded(.down)
        return (UInt16(clamping: max(1, Int(cols))), UInt16(clamping: max(1, Int(rows))))
    }

    func draw(_ grid: Grid, in layer: CAMetalLayer, padding: CGFloat, onPresented: (@Sendable (CFTimeInterval) -> Void)? = nil) {
        guard layer.drawableSize.width > 0, let drawable = layer.nextDrawable(), let cmd = queue.makeCommandBuffer() else { return }
        encode(grid, into: drawable.texture, padding: padding, cmd)
        if let onPresented { drawable.addPresentedHandler { onPresented($0.presentedTime) } }
        cmd.present(drawable)
        cmd.commit()
    }

    /// Renders offscreen and returns BGRA pixels, for the self-test.
    func snapshot(_ grid: Grid, width: Int, height: Int, padding: CGFloat) -> [UInt8] {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d), let cmd = queue.makeCommandBuffer() else { return [] }
        encode(grid, into: texture, padding: padding, cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return pixels
    }

    private func encode(_ grid: Grid, into target: MTLTexture, padding: CGFloat, _ cmd: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let bg = SIMD4<Double>(palette.background) / 255
        pass.colorAttachments[0].clearColor = MTLClearColor(red: bg.x, green: bg.y, blue: bg.z, alpha: 1)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        var (instances, lines) = instances(for: grid)
        if atlas.full { atlas.reset(); (instances, lines) = self.instances(for: grid) }
        // ponytail: a fresh buffer per frame (~300 KB at 200×60); move to a ring of 3 if it shows in a profile.
        if !instances.isEmpty, let buffer = device.makeBuffer(bytes: instances, length: instances.count * MemoryLayout<Instance>.stride) {
            var u = Uniforms(viewport: SIMD2(Float(target.width), Float(target.height)),
                             cellSize: cellSize, origin: SIMD2(repeating: Float(padding)), baseline: baseline,
                             atlasSize: Float(GlyphAtlas.side))
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setRenderPipelineState(backgrounds)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
            enc.setRenderPipelineState(glyphs)
            enc.setFragmentTexture(atlas.texture, index: 0)
            enc.setFragmentTexture(atlas.hasColor ? atlas.colorTexture : atlas.blank, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
            if !lines.isEmpty, let deco = device.makeBuffer(bytes: lines, length: lines.count * MemoryLayout<Instance>.stride) {
                enc.setVertexBuffer(deco, offset: 0, index: 0)
                enc.setRenderPipelineState(decorations)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: lines.count)
            }
        }
        enc.endEncoding()
    }

    /// Each cell's background and glyph, and the underlines and strikeouts drawn over them.
    private func instances(for grid: Grid) -> ([Instance], [Instance]) {
        typealias F = Cell.Flag
        var out = [Instance]()
        var lines = [Instance]()
        let thick = UInt16(max(1, scale.rounded()))
        let under = Int16(min(Float(Int16.max), baseline + Float(thick) * 1.5))   // just under the baseline
        let strike = Int16(baseline - cellSize.y * 0.3)                          // through the middle of lowercase
        out.reserveCapacity(grid.cells.count)
        for row in 0..<grid.rows {
            for col in 0..<grid.cols {
                let c = grid.cells[row * grid.cols + col]
                var fg = palette.resolve(c.fg, indexed: c.flags & F.fgIndexed != 0, rgb: c.flags & F.fgRGB != 0, default: palette.foreground)
                var bg = palette.resolve(c.bg, indexed: c.flags & F.bgIndexed != 0, rgb: c.flags & F.bgRGB != 0, default: palette.background)
                if c.flags & F.inverse != 0 { swap(&fg, &bg) }
                if c.flags & F.dim != 0 { fg = SIMD4(truncatingIfNeeded: SIMD4<UInt16>(truncatingIfNeeded: fg) &* 2 / 3); fg.w = 255 }
                if c.flags & F.hidden != 0 { fg = bg }
                if grid.cursorVisible && grid.cursor == (col, row) { (fg, bg) = (palette.background, palette.cursor) }
                var inst = Instance(cell: SIMD2(UInt16(col), UInt16(row)), fg: fg, bg: bg)
                if c.ch > 32, c.flags & (F.wideSpacer | F.hidden) == 0 {
                    let style = (c.flags & F.bold != 0 ? 1 : 0) | (c.flags & F.italic != 0 ? 2 : 0)
                    let g = atlas.glyph(c.ch, style: style)
                    inst.atlas = g.atlas; inst.size = g.size; inst.offset = g.offset
                    if g.color { inst.fg.w = 0 }  // the shader draws it from the colour atlas
                }
                out.append(inst)
                if c.flags & (F.underline | F.strikeout) != 0, c.flags & F.wideSpacer == 0 {
                    let wide: UInt16 = c.flags & F.wide != 0 ? 2 : 1
                    var bar = Instance(cell: SIMD2(UInt16(col), UInt16(row)), fg: fg, bg: bg)
                    bar.size = SIMD2(wide, thick)
                    if c.flags & F.underline != 0 { bar.offset = SIMD2(0, under); lines.append(bar) }
                    if c.flags & F.strikeout != 0 { bar.offset = SIMD2(0, strike); lines.append(bar) }
                }
            }
        }
        return (out, lines)
    }
}

/// Glyph bitmaps rasterised once by CoreText, packed in shelves: coverage in an R8 texture, and colour glyphs (emoji)
/// in a BGRA one at the same place.
@MainActor
final class GlyphAtlas {
    static let side = 2048
    struct Glyph { var atlas: SIMD2<UInt16> = .zero, size: SIMD2<UInt16> = .zero, offset: SIMD2<Int16> = .zero, color = false }

    let texture: MTLTexture
    private let device: MTLDevice
    /// Made on the first colour glyph (16 MB): most terminals never show one.
    private(set) lazy var colorTexture: MTLTexture = {
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Self.side, height: Self.side, mipmapped: false)
        c.usage = .shaderRead
        return device.makeTexture(descriptor: c)!
    }()
    /// Bound when nothing has needed the colour texture yet.
    private(set) lazy var blank: MTLTexture = {
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        c.usage = .shaderRead
        return device.makeTexture(descriptor: c)!
    }()
    private(set) var hasColor = false
    /// Regular, bold, italic, bold italic: index = style bits.
    let fonts: [CTFont]
    let advance: CGFloat
    private static let symbolFonts = NSFontManager.shared.availableFonts.filter { $0.contains("NerdFont") && $0.hasSuffix("-Regular") }
    private var cache: [UInt64: Glyph] = [:]
    /// Set when a glyph didn't fit. Reset only between frames, so glyphs placed earlier in a frame stay valid.
    private(set) var full = false

    /// ponytail: starts over when full (and in-flight frames may sample new glyphs for a frame); LRU if 2048² ever fills in practice.
    func reset() { cache = [:]; x = 0; y = 0; shelf = 0; full = false }
    private var x = 0, y = 0, shelf = 0

    init(device: MTLDevice, size: CGFloat) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.side, height: Self.side, mipmapped: false)
        d.usage = .shaderRead
        texture = device.makeTexture(descriptor: d)!
        self.device = device
        let regular = NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        let bold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold) as CTFont
        let italic = { (f: CTFont) in CTFontCreateCopyWithSymbolicTraits(f, size, nil, .traitItalic, .traitItalic) ?? f }
        fonts = [regular, bold, italic(regular), italic(bold)]
        var glyph = CGGlyph(0), m = UniChar(77)  // "M"
        CTFontGetGlyphsForCharacters(regular, &m, &glyph, 1)
        advance = CTFontGetAdvancesForGlyphs(regular, .horizontal, &glyph, nil, 1)
    }

    func glyph(_ ch: UInt32, style: Int) -> Glyph {
        let key = UInt64(ch) | UInt64(style) << 32
        if let g = cache[key] { return g }
        let g = rasterize(ch, font: fonts[style])
        cache[key] = g
        return g
    }

    private func rasterize(_ ch: UInt32, font base: CTFont) -> Glyph {
        guard let scalar = Unicode.Scalar(ch) else { return Glyph() }
        let units = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        var font = base
        if !CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) {
            // CoreText's own fallback, then Nerd Fonts: prompts use their private-use icons, which no system font has.
            let size = CTFontGetSize(base)
            let candidates = [CTFontCreateForString(base, String(scalar) as CFString, CFRange(location: 0, length: units.count))]
                + Self.symbolFonts.map { CTFontCreateWithName($0 as CFString, size, nil) }
            guard let found = candidates.first(where: {
                CTFontCopyPostScriptName($0) as String != "LastResort" && CTFontGetGlyphsForCharacters($0, units, &glyphs, units.count)
            }) else { return Glyph() }
            font = found
        }
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &bounds, 1)
        guard !bounds.isEmpty else { return Glyph() }
        let r = bounds.integral.insetBy(dx: -1, dy: -1)
        let w = Int(r.width), h = Int(r.height)
        guard w < Self.side, h < Self.side else { return Glyph() }

        if x + w > Self.side { x = 0; y += shelf; shelf = 0 }
        if y + h > Self.side { full = true; return Glyph() }  // the renderer resets between frames and redraws
        let color = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        if color {
            hasColor = true
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            rgba.withUnsafeMutableBytes { buf in
                // BGRA, premultiplied: what the colour texture holds and the shader returns as is.
                let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                var origin = CGPoint(x: -r.minX, y: -r.minY)
                CTFontDrawGlyphs(font, glyphs, &origin, 1, ctx)
                colorTexture.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w * 4)
            }
            let g = Glyph(atlas: SIMD2(UInt16(x), UInt16(y)), size: SIMD2(UInt16(w), UInt16(h)), offset: SIMD2(Int16(r.minX), Int16(-r.maxY)), color: true)
            x += w
            shelf = max(shelf, h)
            return g
        }
        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            var origin = CGPoint(x: -r.minX, y: -r.minY)
            CTFontDrawGlyphs(font, glyphs, &origin, 1, ctx)
            texture.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w)
        }
        let g = Glyph(atlas: SIMD2(UInt16(x), UInt16(y)), size: SIMD2(UInt16(w), UInt16(h)), offset: SIMD2(Int16(r.minX), Int16(-r.maxY)))
        x += w
        shelf = max(shelf, h)
        return g
    }
}

/// Default and palette colours for the current appearance. Programs choose slots; the theme chooses colours.
struct Palette {
    var foreground: SIMD4<UInt8>
    var background: SIMD4<UInt8>
    var cursor: SIMD4<UInt8>
    var slots: [SIMD4<UInt8>]

    init(_ appearance: NSAppearance) {
        var fg = SIMD4<UInt8>.zero, bg = fg, cursor = fg, base = [SIMD4<UInt8>]()
        appearance.performAsCurrentDrawingAppearance {
            func rgb(_ c: NSColor) -> SIMD4<UInt8> {
                let c = c.usingColorSpace(.sRGB) ?? .black
                let byte = { (v: CGFloat) in UInt8((min(max(v, 0), 1) * 255).rounded()) }
                return SIMD4(byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent), 255)
            }
            fg = rgb(.labelColor.withAlphaComponent(1))
            bg = rgb(Surface.contentNS)  // the terminal sits on surface.content
            cursor = rgb(Ink.ink.nsColor())
            let hues: [NSColor] = [.systemRed, .systemGreen, .systemYellow, .systemBlue, .systemPurple, .systemCyan]
            let normal = [NSColor(white: 0.11, alpha: 1)] + hues + [NSColor(white: 0.78, alpha: 1)]
            let bright = [NSColor(white: 0.56, alpha: 1)] + hues.map { $0.blended(withFraction: 0.25, of: .white)! } + [.white]
            base = (normal + bright).map(rgb)
        }
        foreground = fg
        background = bg
        self.cursor = cursor
        let level: [UInt8] = [0, 95, 135, 175, 215, 255]
        let cube = (0..<216).map { i in SIMD4(level[i / 36], level[i / 6 % 6], level[i % 6], 255) }
        let grays = (0..<24).map { i in let v = UInt8(8 + i * 10); return SIMD4(v, v, v, 255) }
        slots = base + cube + grays
    }

    func resolve(_ c: (UInt8, UInt8, UInt8), indexed: Bool, rgb: Bool, default d: SIMD4<UInt8>) -> SIMD4<UInt8> {
        if rgb { return SIMD4(c.0, c.1, c.2, 255) }
        if indexed { return slots[Int(c.0)] }
        return d
    }
}
