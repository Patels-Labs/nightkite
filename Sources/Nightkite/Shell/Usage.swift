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
            let rows = Self.rows(limits, at: t.date)
            if let first = rows.first {
                Button { shown.toggle() } label: {
                    VStack(alignment: .leading, spacing: Space.s4) {
                        HStack(spacing: Space.s4) {
                            Text("Claude")
                            Spacer(minLength: 0)
                            Text("\(Int(first.used.rounded()))% · \(first.reset.lowercasedFirst)").foregroundStyle(.secondary)
                        }
                        .font(.system(size: 11))
                        Meter(first.used / 100)
                    }
                    .padding(.horizontal, Space.s12)
                    .padding(.top, Space.s8)
                    .padding(.bottom, Space.s12)
                }
                .buttonStyle(RowButtonStyle(selected: shown))
                .popover(isPresented: $shown, arrowEdge: .trailing) { UsagePopover(rows: rows) }
                .help("Claude’s usage")
                .accessibilityLabel("Claude usage, \(first.label), \(Int(first.used.rounded())) percent, \(first.reset)")
            }
        }
    }

    struct Row: Identifiable {
        let id: String
        let label: String
        let used: Double
        let reset: String
    }

    /// Windows in the order the meters show them: the 5 hours, the week, then each model's week.
    static func rows(_ limits: [Limit], at now: Date) -> [Row] {
        Limit.ordered(limits).map { Row(id: $0.window, label: $0.label, used: $0.used(at: now), reset: $0.reset(at: now)) }
    }
}

/// Every window, with what's used and when it resets.
private struct UsagePopover: View {
    let rows: [UsageMeters.Row]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s16) {
            VStack(alignment: .leading, spacing: Space.s8) {
                Text("Claude").nightText(.headline)
                ForEach(rows) { r in
                    VStack(alignment: .leading, spacing: Space.s4) {
                        HStack {
                            Text(r.label)
                            Spacer(minLength: Space.s8)
                            Text("\(Int(r.used.rounded()))%").font(.system(size: 12, design: .monospaced))
                        }
                        .font(.system(size: 12))
                        Meter(r.used / 100)
                        Text(r.reset).nightText(.footnote).foregroundStyle(.secondary)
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
