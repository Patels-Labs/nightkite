// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Mac, the third tab: the paired Mac and how it's reached, Claude's usage limits as its meters show them, this
/// iPhone's own settings, and forgetting the Mac.
public struct MacView: View {
    let remote: Remote
    let forget: () -> Void
    @AppStorage(Opening.settingKey) private var opening = true
    @AppStorage("haptics") private var haptics = true
    @State private var forgetting = false

    public init(remote: Remote, forget: @escaping () -> Void) {
        self.remote = remote
        self.forget = forget
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Header(title: "Mac")
                RowGroup {
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer").font(.system(size: 24)).frame(width: 32)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(remote.macName).font(P.headline)
                            Text(link).font(P.sub).foregroundStyle(P.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 68)
                    .accessibilityElement(children: .combine)
                }
                usage
                RowGroup("THIS IPHONE") {
                    Toggle("Opening animation", isOn: $opening).padding(.horizontal, 16).frame(height: 52)
                    Toggle("Haptics", isOn: $haptics).padding(.horizontal, 16).frame(height: 52)
                }
                .font(P.body)
                RowGroup {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Self.version).foregroundStyle(P.secondary)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    Link(destination: URL(string: "https://github.com/Patels-Labs/nightkite/blob/main/PRIVACY.md")!) {
                        Text("Privacy Policy").foregroundStyle(Color.primary).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).padding(.horizontal, 16).contentShape(Rectangle())
                    }
                    Button { if remote.isDemo { forget() } else { forgetting = true } } label: {
                        Text(remote.isDemo ? "Leave the Demo" : "Forget This Mac").foregroundStyle(P.removed).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).padding(.horizontal, 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .font(P.body)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(P.ground)
        .confirmationDialog("Forget \(remote.macName)?", isPresented: $forgetting, titleVisibility: .visible) {
            Button("Forget This Mac", role: .destructive, action: forget)
        } message: {
            Text("This iPhone stops reaching it. Agents keep running on the Mac. To come back, pair again from Nightkite › Settings › Relay.")
        }
    }

    private var link: String {
        if remote.isDemo { return "Sample agents. Nothing here is real." }
        return switch remote.link {
        case .connecting: "Connecting"
        case let .online(via): "\(via.prefix(1).uppercased() + via.dropFirst()) · encrypted"
        case .offline: "Can’t reach it just now"
        }
    }

    @ViewBuilder private var usage: some View {
        RowGroup("CLAUDE USAGE", foot: remote.limits.isEmpty ? "Shown once Claude has reported its limits, after its first turn on your Mac." : nil) {
            if !remote.limits.isEmpty {
                // Each minute, so a window that started over shows empty without waiting for Claude.
                TimelineView(.everyMinute) { tl in
                    VStack(spacing: 16) {
                        ForEach(remote.limits, id: \.window) { l in Meter(limit: l, now: tl.date) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–" }
}

private struct Meter: View {
    let limit: Limit
    let now: Date

    var body: some View {
        let used = limit.used(at: now)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(limit.label).font(P.body)
                Spacer(minLength: 8)
                Text(limit.reset(at: now)).font(P.sub).foregroundStyle(P.secondary)
            }
            GeometryReader { g in
                Capsule().fill(P.fill)
                    .overlay(alignment: .leading) { Capsule().fill(Color.primary).frame(width: g.size.width * min(1, used / 100)) }
            }
            .frame(height: 8)
            Text("\(Int(used.rounded()))% used").font(P.foot).foregroundStyle(P.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(limit.label), \(Int(used.rounded())) percent used, \(limit.reset(at: now))")
    }
}
