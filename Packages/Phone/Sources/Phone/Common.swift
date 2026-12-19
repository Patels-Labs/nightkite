// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// A session's state at a glance, drawn as on the Mac: a spinning arc while it works, a ring with a mark otherwise.
struct Glyph: View {
    let state: SessionState
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var turn = false

    var body: some View {
        ZStack {
            if ring { Circle().stroke(P.secondary, lineWidth: 1.4) }
            mark.stroke(P.secondary, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                .rotationEffect(.degrees(spins && turn ? 360 : 0))
                .animation(spins && !still ? .linear(duration: 1.1).repeatForever(autoreverses: false) : nil, value: spins && turn)  // also when it starts working later
        }
        .padding(2.5)  // the 16-point glyph's 2-point margin, at 20 points
        .frame(width: 20, height: 20)
        .onAppear { turn = true }
        .accessibilityHidden(true)
    }

    private var spins: Bool { state == .working || state == .starting }
    private var ring: Bool { !spins }

    /// In the glyph's 12-point box (its circle has radius 6).
    private var mark: Path {
        Path { p in
            let s = 15.0 / 12.0  // drawn in 16-unit space, centred on (8, 8); the box is 12 units wide from (2, 2)
            func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: (x - 2) * s, y: (y - 2) * s) }
            switch state {
            case .working, .starting:
                p.addArc(center: pt(8, 8), radius: 6 * s, startAngle: .degrees(-90), endAngle: .degrees(180), clockwise: false)
            case .needsYou:
                p.move(to: pt(8, 4.8)); p.addLine(to: pt(8, 8.4))
                p.move(to: pt(8, 10.9)); p.addLine(to: pt(8, 11.1))
            case .idle:
                p.move(to: pt(5.4, 8.2)); p.addLine(to: pt(7.2, 10)); p.addLine(to: pt(10.6, 6.3))
            case .ended:
                p.move(to: pt(6, 6)); p.addLine(to: pt(10, 10))
                p.move(to: pt(10, 6)); p.addLine(to: pt(6, 10))
            }
        }
    }
}

/// The agent asks before it acts, where you have the context. Deny or Allow; the answer goes to the Mac at once.
/// `answer` gives back what went wrong, if anything (answering may be turned off on the Mac).
struct AskCard: View {
    /// Which session, when it's shown away from it (on Agents).
    var context: String?
    let title: String
    var why: String?
    let arg: String
    let answer: (Bool) async -> String?

    @State private var answering = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let context { Text(context).font(P.sub).foregroundStyle(P.secondary).lineLimit(1) }
                Text(title).font(P.headline)
                if let why { Text(why).font(P.sub).foregroundStyle(P.secondary) }
            }
            if !arg.isEmpty {
                Text(arg)
                    .font(P.mono)
                    .lineLimit(6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)  // no box in the card: one fill per level
            }
            HStack(spacing: 8) {
                Button("Deny") { reply(false) }.buttonStyle(Capsule44())
                Button("Allow") { reply(true) }.buttonStyle(Capsule44(prominent: true))
            }
            .disabled(answering)
            if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed) }
        }
        .padding(16)
        .card()  // the same group shape as its neighbours on Agents
        .accessibilityElement(children: .contain)
    }

    private func reply(_ allow: Bool) {
        answering = true
        Task {
            failure = await answer(allow)
            answering = false
        }
    }
}

/// How an ask reads, the same on the Mac and the phone.
func askWords(tool: String, arg: String, folder: String?) -> (why: String, arg: String) {
    ("\(tool == "Bash" ? "A command" : tool) in \(folder ?? "this folder")", tool == "Bash" && !arg.isEmpty ? "$ \(arg)" : arg)
}
