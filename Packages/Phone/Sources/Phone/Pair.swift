// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// Pairing, once: scan the code the Mac shows (or paste its link), compare 4 digits while you accept on the Mac,
/// then paired. The camera comes from the app (it's the iPhone's), so this builds anywhere.
public enum PairStep: Equatable, Sendable {
    case scan
    /// Reaching the Mac, before the digits.
    case reaching
    case compare(digits: String)
    case paired(mac: String, via: String)
}

public struct PairView<Camera: View>: View {
    public typealias Step = PairStep
    let step: Step
    let failure: String?
    let camera: Camera
    let paste: () -> Void
    let cancel: () -> Void
    let done: () -> Void
    let demo: () -> Void

    public init(step: Step, failure: String?, @ViewBuilder camera: () -> Camera, paste: @escaping () -> Void, cancel: @escaping () -> Void, done: @escaping () -> Void, demo: @escaping () -> Void = {}) {
        self.step = step
        self.failure = failure
        self.camera = camera()
        self.paste = paste
        self.cancel = cancel
        self.done = done
        self.demo = demo
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Pair with your Mac").font(P.title)
                Text("Once, like Bluetooth. No account.").font(P.sub).foregroundStyle(P.secondary)
            }
            .padding(.top, 8)
            switch step {
            case .scan: scan
            case .reaching: reaching
            case let .compare(digits): compare(digits)
            case let .paired(mac, via): paired(mac, via)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(P.ground)
        .animation(P.bouncy, value: step)
    }

    private var scan: some View {
        VStack(spacing: 20) {
            camera
                .frame(width: 300, height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
                .overlay(Brackets().stroke(P.ink, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)).frame(width: 196, height: 196))
                .accessibilityLabel("Camera: point it at the pairing code")
            VStack(spacing: 4) {
                Text("Scan the code on your Mac").font(P.headline)
                Text("In Nightkite: Settings › Relay › Show Code. It works once, for 10 minutes.").font(P.sub).foregroundStyle(P.secondary)
            }
            .multilineTextAlignment(.center)
            if let failure { Text(failure).font(P.sub).foregroundStyle(P.removed).multilineTextAlignment(.center) }
            Spacer(minLength: 0)
            Button(action: paste) { Text("Paste a Pairing Link").font(P.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50) }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
            Button(action: demo) { Text("Look Around First").font(P.body).foregroundStyle(P.ink).frame(maxWidth: .infinity, minHeight: P.target).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens a demo with sample agents. Nothing is sent anywhere.")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
        .padding(.bottom, 24)
    }

    private var reaching: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Reaching your Mac").font(P.sub).foregroundStyle(P.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 96)
    }

    private func compare(_ digits: String) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                Text("Your Mac shows 4 digits too").font(P.sub).foregroundStyle(P.secondary)
                Text(digits.map(String.init).joined(separator: " "))
                    .font(.system(size: 56, weight: .semibold, design: .monospaced))
                    .accessibilityLabel("Digits \(digits.map(String.init).joined(separator: " "))")
                    .transition(.offset(y: -12).combined(with: .opacity))
                Text("If they’re the same, press Accept on your Mac. If not, refuse there: someone else may be pairing.")
                    .font(P.sub).foregroundStyle(P.secondary).multilineTextAlignment(.center).frame(maxWidth: 280)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for your Mac").font(P.sub).foregroundStyle(P.secondary)
                }
            }
            .padding(.vertical, 24)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
            .card(24)
            .padding(.top, 32)
            Spacer(minLength: 0)
            Button(action: cancel) { Text("Cancel").font(P.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50) }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
                .padding(.bottom, 24)
        }
    }

    private func paired(_ mac: String, _ via: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundStyle(.white, P.ink)
            Text("Paired with \(mac)").font(.system(size: 22, weight: .semibold))
            Text("\(via.prefix(1).uppercased() + via.dropFirst()). Your Mac can remove this iPhone any time in Settings › Relay.")
                .font(P.sub).foregroundStyle(P.secondary).multilineTextAlignment(.center).frame(maxWidth: 300)
            Spacer(minLength: 0)
            Button(action: done) { Text("Show My Agents").font(P.body.weight(.semibold)).foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 50).background(P.ink, in: Capsule()) }
                .buttonStyle(.plain)
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }
}

/// The four corners of the scan frame.
private struct Brackets: Shape {
    func path(in r: CGRect) -> Path {
        let l: CGFloat = 40, c: CGFloat = 20
        var p = Path()
        for (corner, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1, 1), (CGPoint(x: r.maxX, y: r.maxY), -1, -1), (CGPoint(x: r.minX, y: r.maxY), 1, -1)] {
            p.move(to: CGPoint(x: corner.x, y: corner.y + dy * l))
            p.addLine(to: CGPoint(x: corner.x, y: corner.y + dy * c))
            p.addQuadCurve(to: CGPoint(x: corner.x + dx * c, y: corner.y), control: corner)
            p.addLine(to: CGPoint(x: corner.x + dx * l, y: corner.y))
        }
        return p
    }
}
