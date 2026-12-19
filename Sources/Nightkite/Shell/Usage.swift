// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// The rate-limit meters at the foot of the sidebar: how much of Claude's 5-hour window is used and when it starts
/// over. Click for every window, in a popover. Shown once Claude has reported its limits (after a first turn).
struct UsageMeters: View {
    let limits: [Limit]
    @State private var shown = false

    var body: some View {
        // Each minute, so a window that started over shows empty without waiting for Claude.
        TimelineView(.everyMinute) { t in
            let limits = Limit.ordered(limits)
            if let first = limits.first {
                let used = first.used(at: t.date), reset = first.reset(at: t.date)
                Button { shown.toggle() } label: {
                    VStack(alignment: .leading, spacing: Space.s4) {
                        HStack(spacing: Space.s4) {
                            Text("Claude")
                            Spacer(minLength: 0)
                            Text("\(Int(used.rounded()))% · \(reset.lowercasedFirst)").foregroundStyle(.secondary)
                        }
                        .font(.system(size: 11))
                        Meter(used / 100)
                    }
                    .padding(.horizontal, Space.s12)
                    .padding(.top, Space.s8)
                    .padding(.bottom, Space.s12)
                }
                .buttonStyle(RowButtonStyle(selected: shown))
                .popover(isPresented: $shown, arrowEdge: .trailing) { UsagePopover(limits: limits, now: t.date) }
                .help("Claude’s usage")
                .accessibilityLabel("Claude usage, \(first.label), \(Int(used.rounded())) percent, \(reset)")
            }
        }
    }
}

/// Every window, with what's used and when it resets.
private struct UsagePopover: View {
    let limits: [Limit]
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s16) {
            VStack(alignment: .leading, spacing: Space.s8) {
                Text("Claude").nightText(.headline)
                ForEach(limits, id: \.window) { l in
                    VStack(alignment: .leading, spacing: Space.s4) {
                        HStack {
                            Text(l.label)
                            Spacer(minLength: Space.s8)
                            Text("\(Int(l.used(at: now).rounded()))%").font(.system(size: 12, design: .monospaced))
                        }
                        .font(.system(size: 12))
                        Meter(l.used(at: now) / 100)
                        Text(l.reset(at: now)).nightText(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Claude reports these after each turn in Nightkite, chat or terminal. Use outside Nightkite shows up after the next one here.")
                .nightText(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.s16)
        .frame(width: 360)
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
