import AppKit
import LoomKit
import Shuttle
import SwiftUI
import UniformTypeIdentifiers

/// Something going with the next message: an image (sent to agents that take them), a file (mentioned by path, so
/// the agent reads it), or a long paste (folded into a chip so the box stays readable).
struct Attachment: Identifiable, Equatable {
    enum Kind: Equatable {
        case image(ChatImage, NSImage)
        case file(String)
        case paste(String)
    }

    let id = UUID()
    let kind: Kind

    static func == (a: Attachment, b: Attachment) -> Bool { a.id == b.id }

    /// A file from Finder or the Files pane: an image when it is one, else a file to mention.
    static func from(_ url: URL) -> Attachment? {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), let image = NSImage(contentsOf: url) {
            return from(image)
        }
        return url.isFileURL ? Attachment(kind: .file(url.path)) : nil
    }

    /// An image, made small enough to send (a message is one 1 MB frame, so each stays under ~200 KB), with a
    /// preview for the conversation.
    static func from(_ image: NSImage) -> Attachment? {
        let tries: [(CGFloat, CGFloat)] = [(1568, 0.8), (1568, 0.6), (1200, 0.6), (900, 0.55), (700, 0.5)]
        guard let data = tries.lazy.compactMap({ encode(image, max: $0.0, quality: $0.1) }).first(where: { $0.count <= maxBytes }),
              let preview = encode(image, max: 160, quality: 0.7) else { return nil }
        return Attachment(kind: .image(ChatImage(mediaType: "image/jpeg", data: data.base64EncodedString(), preview: preview.base64EncodedString()), image))
    }

    private static func encode(_ image: NSImage, max: CGFloat, quality: CGFloat) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height), k = min(1, max / Swift.max(w, h))
        let size = NSSize(width: (w * k).rounded(), height: (h * k).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()  // JPEG has no alpha: transparent parts read as white, not black
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: cg, size: size).draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    /// Bytes of one image as sent (base64 grows it by a third); a message's images share well under 1 MB.
    static let maxBytes = 150_000
    /// All of a message's images, base64.
    static func size(_ all: [Attachment]) -> Int {
        all.reduce(0) { n, a in if case let .image(i, _) = a.kind { n + i.data.count + i.preview.count } else { n } }
    }

    /// Pastes longer than this fold into a chip.
    static func isLong(_ text: String) -> Bool { text.count > 1200 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 15 }
}

/// What `/` or `@` is asking for, read from the end of the draft.
enum Trigger: Equatable {
    case command(String)
    case mention(String)

    static func of(_ draft: String) -> Trigger? {
        if draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) { return .command(String(draft.dropFirst())) }
        guard let last = draft.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace).last, last.hasPrefix("@") else { return nil }
        return .mention(String(last.dropFirst()))
    }
}

/// A list that opens above the composer (commands, files). The lens follows the keyboard and the pointer
/// (`motion.follow`); it appears from the composer's corner (`scale.appear`, `motion.bouncy`).
struct PickList: View {
    struct Row: Identifiable, Equatable {
        let id: String
        let symbol: String?
        let mark: String?
        let title: String
        let match: String
        let detail: String
        let trailing: String
    }

    let title: String
    let rows: [Row]
    @Binding var selected: Int
    let hints: [String]
    let pick: (Row) -> Void
    @Namespace private var lens

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).loomText(.headline).frame(height: Height.h24).padding(.horizontal, Space.s12)
            if rows.isEmpty {
                Text("Nothing matches").foregroundStyle(.secondary).frame(height: 34).padding(.horizontal, Space.s12)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                            line(row, on: i == selected)
                                .id(i)
                                .contentShape(Rectangle())
                                .onHover { if $0 { withAnimation(Motion.follow.animation) { selected = i } } }
                                .onTapGesture { pick(row) }
                        }
                    }
                }
                .frame(height: rows.prefix(7).reduce(0) { $0 + ($1.detail.isEmpty ? 34 : 42) })
                .onChange(of: selected) { _, i in proxy.scrollTo(i) }
            }
            HStack(spacing: Space.s12) { ForEach(hints, id: \.self) { Text($0) } }
                .loomText(.footnote).frame(height: Height.h28).padding(.horizontal, Space.s12)
        }
        .padding(6)
        .frame(width: 440, alignment: .leading)
        .glassSurface(radius: Radius.lg)
    }

    private func line(_ row: Row, on: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if let s = row.symbol { Image(systemName: s).font(.system(size: 13)) } else { Text(row.mark ?? "").font(.system(size: 13, weight: .semibold, design: .monospaced)) }
            }
            .foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.bold(row.title, row.match)).lineLimit(1)
                if !row.detail.isEmpty { Text(row.detail).loomText(.footnote).lineLimit(1) }
            }
            Spacer(minLength: 0)
            if !row.trailing.isEmpty { Text(row.trailing).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, Space.s12)
        .frame(maxWidth: .infinity, minHeight: row.detail.isEmpty ? 34 : 42)
        .background {
            if on { RoundedRectangle(cornerRadius: Radius.sm, style: .continuous).fill(Color.primary.opacity(0.1)).matchedGeometryEffect(id: "lens", in: lens) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
    }

    /// The matched part of a name in bold.
    static func bold(_ s: String, _ q: String) -> AttributedString {
        var a = AttributedString(s)
        guard !q.isEmpty, let r = s.range(of: q, options: .caseInsensitive), let ar = Range(r, in: a) else { return a }
        a[ar].font = .system(size: 13, weight: .semibold)
        return a
    }
}

/// Model and effort, in the popover style the app already uses (Relay): 16 pt in, groups as cards, headlines
/// above, a footnote under. What's offered comes from the agent.
struct ModelPopover: View {
    let info: ChatInfo
    let fast: Bool
    let choose: (_ model: String?, _ effort: String?) -> Void
    let openTerminal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            if !info.models.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Model").loomText(.headline).padding(.horizontal, Space.s12).padding(.top, Space.s4)
                    ChoiceCard {
                        ForEach(info.models) { m in
                            ChoiceRow(symbol: nil, title: m.name, detail: m.detail, chosen: m.id == info.model) { choose(m.id, nil) }
                        }
                    }
                }
            }
            if !info.efforts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Effort").loomText(.headline).padding(.horizontal, Space.s12)
                    ChoiceTrack("Effort", options: info.efforts.map { .init(id: $0.id, name: $0.name) }, chosen: info.effort, fill: true) { choose(nil, $0) }
                    Text("Higher effort thinks longer and uses more of your plan’s limits.")
                        .loomText(.footnote).fixedSize(horizontal: false, vertical: true).padding(.horizontal, Space.s12)
                }
            }
            if fast {
                ChoiceCard {
                    HStack(spacing: 10) {
                        Image(systemName: "bolt").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Fast mode").loomText(.body)
                            Text("In the terminal view").loomText(.footnote).lineLimit(1)
                        }
                        .layoutPriority(1)
                        Spacer(minLength: Space.s8)
                        Button("Open Terminal", action: openTerminal)
                            .quietButton(small: true)
                            .fixedSize()
                    }
                    .padding(.horizontal, Space.s8)
                    .frame(minHeight: 42)
                }
            }
        }
        .padding(Space.s8)  // concentric: the popover's corner, less 8, is the cards' 12
        .frame(width: 392)  // room for six efforts in the native segmented control
    }
}

/// The permission mode, the same way: a card of modes saying what each will and won't do, and the shortcut.
struct ModePopover: View {
    let modes: [ChatChoice]
    let chosen: String
    let pick: (String) -> Void

    /// Each mode's tile, by what it lets the agent do (Claude's ids, and the usual ACP ones): asking in orange,
    /// editing freely in green, planning in blue, deciding for itself in purple, skipping permission in red.
    static func icon(_ m: ChatChoice) -> (symbol: String, tile: Color) {
        let id = (m.id + " " + m.name).lowercased()
        if id.contains("bypass") || id.contains("dontask") || id.contains("yolo") || id.contains("skip") { return ("exclamationmark.shield.fill", Color(nsColor: .systemRed)) }
        if id.contains("plan") { return ("list.bullet.clipboard.fill", Color(nsColor: .systemBlue)) }
        if id.contains("accept") || m.id.lowercased().contains("edit") { return ("square.and.pencil", Color(nsColor: .systemGreen)) }  // by id: "Ask before edits" says edits too
        if id.contains("auto") { return ("wand.and.sparkles", Color(nsColor: .systemPurple)) }
        return ("hand.raised.fill", Color(nsColor: .systemOrange))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permission mode").loomText(.headline).padding(.horizontal, Space.s12).padding(.top, Space.s4)
            ChoiceCard {
                ForEach(modes) { m in
                    let icon = Self.icon(m)
                    ChoiceRow(symbol: icon.symbol, tile: icon.tile, title: m.name, detail: m.detail, chosen: m.id == chosen) { pick(m.id) }
                }
            }
            HStack(spacing: Space.s8) {
                KeycapRow(["⇧", "⇥"])
                Text("Shift-Tab in the reply box moves to the next mode").loomText(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Space.s12)
            .padding(.top, 6)
        }
        .padding(Space.s8)  // concentric: the popover's corner, less 8, is the cards' 12
        .frame(width: 376)  // room for the tiles and a one-line description
    }
}

/// What's using the context window, from the agent itself, in the same popover style; Compact Now when it takes
/// /compact.
struct ContextPopover: View {
    let context: ChatContext
    let compact: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context").loomText(.headline)
                Spacer()
                Text("\(Block.tokens(context.used)) of \(Block.tokens(context.max)) · \(Int((context.fraction * 100).rounded()))%")
                    .font(LoomFont.mono.font).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Space.s12)
            ChoiceCard {
                VStack(spacing: 0) {
                    GeometryReader { g in
                        HStack(spacing: 1) {
                            ForEach(Array(bars.enumerated()), id: \.offset) { i, p in
                                Rectangle().fill(Self.shade(i)).frame(width: max(2, g.size.width * Double(p.tokens) / Double(max(context.max, 1))))
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(height: 6)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                    .padding(.horizontal, Space.s8)
                    .padding(.vertical, Space.s12)
                    ForEach(Array(context.parts.prefix(6).enumerated()), id: \.offset) { i, p in
                        HStack(spacing: Space.s8) {
                            Circle().fill(Self.shade(i)).frame(width: 8, height: 8)
                            Text(p.name).loomText(.body)
                            Spacer()
                            Text(Block.tokens(p.tokens)).font(LoomFont.mono.font).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, Space.s8)
                        .frame(height: 28)
                    }
                }
            }
            HStack(alignment: .top, spacing: Space.s12) {
                Text("The agent compacts on its own before the window fills.").loomText(.footnote).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let compact { Button("Compact Now", action: compact).quietButton(small: true).fixedSize() }
            }
            .padding(.horizontal, Space.s12)
        }
        .padding(Space.s8)
        .frame(width: 304)
    }

    private var bars: [ChatContext.Part] { context.parts.isEmpty ? [.init(name: "Used", tokens: context.used)] : Array(context.parts.prefix(6)) }

    /// Ink for the biggest part, then secondary shades: one colour, as the design system asks.
    static func shade(_ i: Int) -> Color {
        i == 0 ? Ink.ink.color : Color.primary.opacity([0.5, 0.3, 0.18, 0.12, 0.08][min(i - 1, 4)])
    }
}

/// The ring that says how full the context is; ink past 80%.
struct ContextRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 2)
            Circle().trim(from: 0, to: max(0.02, fraction))
                .stroke(fraction >= 0.8 ? AnyShapeStyle(Ink.ink.color) : AnyShapeStyle(.secondary), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 13, height: 13)
        .animation(Motion.smooth.animation, value: fraction)
    }
}

/// A chip in the composer's bar: an attachment, with × on hover.
struct AttachmentChip: View {
    let attachment: Attachment
    let folder: String?
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        Group {
            switch attachment.kind {
            case let .image(_, image):
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                    .overlay(alignment: .topTrailing) { close.offset(x: 6, y: -6) }
                    .help("Image")
            case let .file(path):
                chip(symbol: "doc", title: Self.relative(path, folder))
            case let .paste(text):
                chip(symbol: "text.alignleft", title: "Pasted · \(text.split(separator: "\n", omittingEmptySubsequences: false).count) lines")
            }
        }
        .onHover { h in withAnimation(Motion.snap.animation) { hovering = h } }
        .transition(.asymmetric(insertion: .scale(scale: Scale.appear).combined(with: .opacity), removal: .scale(scale: Scale.press).combined(with: .opacity)))
    }

    private var close: some View {
        IconButton("xmark", help: "Remove", small: true, filled: true, action: remove)
            .background(.background, in: Circle())
            .opacity(hovering ? 1 : 0)
    }

    private func chip(symbol: String, title: String) -> some View {
        TagChip(title, symbol: symbol, remove: remove).frame(maxWidth: 260)
    }

    static func relative(_ path: String, _ folder: String?) -> String {
        guard let folder, path.hasPrefix(folder + "/") else { return (path as NSString).lastPathComponent }
        return String(path.dropFirst(folder.count + 1))
    }
}
