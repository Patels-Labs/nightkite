// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// About one session, from its title: its agent and folder, state, model and context, the files it changed, and
/// switching how it shows or ending it.
public struct SessionInfoSheet: View {
    let remote: Remote
    let id: String
    let done: () -> Void
    @State private var ending = false
    @State private var failure: String?
    @Environment(\.go) private var go

    public init(remote: Remote, id: String, done: @escaping () -> Void) {
        self.remote = remote
        self.id = id
        self.done = done
    }

    public var body: some View {
        if let s = remote.session(id) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.title).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                            Text("\(remote.name(of: s)) · \(remote.folder(s.folder)?.name ?? "")").font(P.sub).foregroundStyle(P.secondary)
                        }
                        Spacer(minLength: 0)
                        Button(action: done) { Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary) }
                            .buttonStyle(GlassCircle())
                            .accessibilityLabel("Done")
                    }
                    RowGroup {
                        row("State", state(s))
                        if let info = remote.chatInfo[s.id] {
                            if let model = info.models.first(where: { $0.id == info.model })?.name {
                                row("Model", [model, info.efforts.first { $0.id == info.effort }.map { "\($0.name.lowercased()) effort" }].compactMap { $0 }.joined(separator: " · "))
                            }
                            if let c = info.context, c.max > 0 { row("Context", "\(Int((Double(c.used) / Double(c.max) * 100).rounded()))% used") }
                        }
                        row("Started", Date(timeIntervalSince1970: TimeInterval(s.created)).formatted(.relative(presentation: .named)).capitalizedFirst)
                    }
                    let files = remote.changed(by: s)
                    if !files.isEmpty {
                        RowGroup("FILES IT CHANGED") {
                            ForEach(files, id: \.path) { f in
                                Button { done(); go(.diff(folder: s.folder, path: f.path)) } label: { FileRow(remote: remote, entry: f) }.buttonStyle(.plain)
                            }
                        }
                    }
                    if s.state != .ended {
                        RowGroup(foot: failure) {
                            if s.agent == .claude {
                                action(s.chat ? "Show as Terminal" : "Show as Chat", s.chat ? "apple.terminal" : "bubble.left", P.ink) {
                                    Task { failure = await remote.setView(s.id, chat: !s.chat) }
                                }
                            }
                            action("End Session", "stop", P.removed) { ending = true }
                        }
                    }
                }
                .padding(16)
            }
            .background(P.ground)
            .watchingFiles(remote, [s.folder])
            .confirmationDialog("End \(s.title)?", isPresented: $ending, titleVisibility: .hidden) {
                Button("End Session", role: .destructive) {
                    Task {
                        failure = await remote.end(s.id)
                        if failure == nil { done() }
                    }
                }
            } message: {
                Text("\(remote.name(of: s)) stops and the session ends. Its chat stays in Nightkite, and you can resume it from your Mac.")
            }
        } else {
            Gone(text: "This session is gone from your Mac.")
        }
    }

    private func state(_ s: Session) -> String {
        switch s.state {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .idle: "Ready to review"
        case .starting: "Starting"
        case .ended: "Ended"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(P.secondary).lineLimit(1)
        }
        .font(P.body)
        .padding(.horizontal, 16)
        .frame(height: 52)
        .accessibilityElement(children: .combine)
    }

    private func action(_ label: String, _ symbol: String, _ color: Color, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Label(label, systemImage: symbol)
                .font(P.body)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension String {
    /// "In 2 hours" from "in 2 hours".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
