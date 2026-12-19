// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// The phone's tokens, from the design's "Nightkite on iPhone" boards: Glass & Motion at the phone's sizes (17 pt text,
/// 44 pt targets, the grouped-list ground with white cards).
public enum P {
    // Colours: each a light and a dark value.
    static let ground = Color.dynamic(light: 0xF2F2F7, dark: 0x000000)
    static let card = Color.dynamic(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let terminal = Color.dynamic(light: 0xFBFBFD, dark: 0x161619)
    /// Secondary text, dark enough to pass 4.5:1 on cards and the ground (the system's secondary label doesn't).
    static let secondary = Color.dynamic(light: 0x5B5B63, dark: 0xAEAEB5)
    static let fill = Color.primary.opacity(0.12)
    static let added = Color.dynamic(light: 0x1A7F37, dark: 0x56D364)
    static let addedFill = added.opacity(0.1)
    static let removed = Color.dynamic(light: 0xCF222E, dark: 0xFF7B72)
    static let removedFill = removed.opacity(0.1)
    /// The accent ("ink"): the user's, as on the Mac.
    static let ink = Color.accentColor

    // Type. On the phone it follows Dynamic Type; rendered on a Mac, the iPhone's default sizes.
    #if os(iOS)
    static let title = Font.largeTitle.bold()
    static let headline = Font.headline
    static let body = Font.body
    static let sub = Font.subheadline
    static let foot = Font.footnote
    static let caption = Font.caption.weight(.semibold)
    static let mono = Font.system(.subheadline, design: .monospaced)
    static let monoSmall = Font.system(.footnote, design: .monospaced)
    static let monoTiny = Font.system(.caption, design: .monospaced)
    #else
    static let title = Font.system(size: 34, weight: .bold)
    static let headline = Font.system(size: 17, weight: .semibold)
    static let body = Font.system(size: 17)
    static let sub = Font.system(size: 15)
    static let foot = Font.system(size: 13)
    static let caption = Font.system(size: 13, weight: .semibold)
    static let mono = Font.system(size: 15, design: .monospaced)
    static let monoSmall = Font.system(size: 13, design: .monospaced)
    static let monoTiny = Font.system(size: 12, design: .monospaced)
    #endif

    // Shape and space (4 pt grid).
    static let radiusCard: CGFloat = 20
    static let radiusTile: CGFloat = 16
    static let radiusInner: CGFloat = 12
    static let row: CGFloat = 60
    static let target: CGFloat = 44

    // Motion (Glass & Motion's springs).
    static let quick = Animation.spring(duration: 0.25, bounce: 0)
    static let smooth = Animation.spring(duration: 0.35, bounce: 0.05)
    static let bouncy = Animation.spring(duration: 0.4, bounce: 0.2)

    /// A diff line's words and fill, by its sign.
    static func diff(_ sign: Character) -> (text: Color, fill: Color) {
        sign == "+" ? (added, addedFill) : sign == "-" ? (removed, removedFill) : (.primary, .clear)
    }
}

extension Color {
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        func rgb(_ v: UInt32) -> (Double, Double, Double) { (Double(v >> 16 & 0xFF) / 255, Double(v >> 8 & 0xFF) / 255, Double(v & 0xFF) / 255) }
        let (l, d) = (rgb(light), rgb(dark))
        #if os(iOS)
        return Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : UIColor(red: l.0, green: l.1, blue: l.2, alpha: 1) })
        #else
        return Color(NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : NSColor(red: l.0, green: l.1, blue: l.2, alpha: 1) })
        #endif
    }
}

/// A 44 pt capsule: the one primary action in ink, the others on a quiet fill.
struct Capsule44: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(P.body.weight(.semibold))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: P.target)
            .background(prominent ? AnyShapeStyle(P.ink) : AnyShapeStyle(P.fill), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.12, bounce: 0), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// A round 44 pt glass button for chrome (back, +, close).
struct GlassCircle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: P.target, height: P.target)
            .glassEffect(.regular.interactive(), in: Circle())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .contentShape(Circle())
    }
}

extension View {
    /// A card on the ground: the content surface, never glass.
    func card(_ radius: CGFloat = P.radiusCard) -> some View {
        background(P.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
