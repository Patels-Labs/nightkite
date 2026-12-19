// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// New Agent, from + on Agents: the prompt first, then which folder, which agent, chat or terminal. Start runs it
/// on the Mac and opens it.
public struct NewAgentSheet: View {
    let remote: Remote
    let started: (Session) -> Void
    let cancel: () -> Void
    @State private var prompt = ""
    @State private var folder: UInt32?
    /// "claude", "codex" or "acp:<id>".
    @State private var pick = "claude"
    private var agent: Agent { pick == "codex" ? .codex : pick.hasPrefix("acp:") ? .acp : .claude }
    private var acp: AcpAgent? { remote.agents.first { "acp:\($0.id)" == pick } }
    @State private var chat = true
    @State private var starting = false
    @State private var failure: String?
    @FocusState private var writing: Bool

    /// `folder`: the one to start in (from a folder's +); else the first.
    public init(remote: Remote, folder: UInt32? = nil, started: @escaping (Session) -> Void, cancel: @escaping () -> Void) {
        self.remote = remote
        self.started = started
        self.cancel = cancel
        _folder = State(initialValue: folder)
    }

    private var chosen: Folder? { remote.folders.first { $0.id == folder } ?? remote.folders.first }
    /// Chat is Claude's (it speaks JSON); Codex runs in its terminal.
    private var chatAllowed: Bool { agent == .claude || agent == .acp }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Button(action: cancel) { Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary) }
                    .buttonStyle(GlassCircle())
                    .accessibilityLabel("Cancel")
                Text("New Agent").font(P.headline).frame(maxWidth: .infinity)
                Button(action: start) {
                    Text("Start").font(P.body.weight(.semibold)).foregroundStyle(.white).padding(.horizontal, 18).frame(height: P.target).background(P.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(starting || chosen == nil)
                .opacity(starting || chosen == nil ? 0.5 : 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("PROMPT").font(P.caption).foregroundStyle(P.secondary).padding(.horizontal, 16)
                TextField("What should it do?", text: $prompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(P.body)
                    .lineLimit(4...8)
                    .focused($writing)
                    .padding(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                    .frame(minHeight: 132, alignment: .top)
                    .card(P.radiusTile)
                    .accessibilityLabel("Prompt")
            }
            VStack(spacing: 0) {
                row("Folder") {
                    Menu {
                        ForEach(remote.folders) { f in Button(f.name) { folder = f.id } }
                    } label: {
                        HStack(spacing: 4) {
                            Text(chosen?.name ?? "No folder")
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 12, weight: .semibold))
                        }
                        .font(P.body).foregroundStyle(P.secondary).frame(minHeight: P.target)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                }
                row("Agent") {
                    // Claude Code, Codex, and the ACP agents installed on the Mac.
                    Menu {
                        Picker("Agent", selection: $pick) {
                            Text("Claude Code").tag("claude")
                            Text("Codex").tag("codex")
                            ForEach(remote.agents.filter { $0.found != nil }) { a in Text(a.name).tag("acp:\(a.id)") }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(acp?.name ?? agent.name)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 12, weight: .semibold))
                        }
                        .font(P.body).foregroundStyle(P.secondary).frame(minHeight: P.target)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                }
                if agent != .acp {
                    row("Open as") {
                        Picker("Open as", selection: Binding(get: { chat && chatAllowed }, set: { chat = $0 })) {
                            Text("Chat").tag(true)
                            Text("Terminal").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .disabled(!chatAllowed)
                    }
                }
            }
            .padding(.vertical, 4)
            .card(P.radiusTile)
            Text(foot).font(P.foot).foregroundStyle(P.secondary).padding(.horizontal, 16)
            if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed).padding(.horizontal, 16) }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(P.ground)
        .onAppear { writing = true }
    }

    private var foot: String {
        let place = chosen.map { "Runs in \(Self.tilde($0.path)) on your Mac." } ?? "Open a folder in Nightkite on your Mac first."
        return chatAllowed ? "\(place) Chat and terminal are the same session: switch any time." : "\(place) Codex runs in its terminal."
    }

    private func row(_ label: String, @ViewBuilder _ control: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(label).font(P.body)
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }

    private func start() {
        guard let f = chosen else { return }
        starting = true
        failure = nil
        Task {
            switch await remote.start(in: f.id, agent: agent, prompt: prompt, chat: agent == .acp || (chat && chatAllowed), acp: acp?.id) {
            case let .success(s): started(s)
            case let .failure(r): failure = r.message
            }
            starting = false
        }
    }

    /// `/Users/you/code/x` as `~/code/x`.
    static func tilde(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[1] == "Users" else { return path }
        return "~/" + parts.dropFirst(3).joined(separator: "/")
    }
}
