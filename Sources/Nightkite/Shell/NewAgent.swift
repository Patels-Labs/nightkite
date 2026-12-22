// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// The toolbar's primary action (⌘N). Opens a glass popover to start an agent in a folder.
struct NewAgentButton: View {
    let daemon: Daemon
    @Bindable var workspace: Workspace

    var body: some View {
        Button { workspace.newAgentShown.toggle() } label: { Image(systemName: "plus").font(.system(size: 14, weight: .semibold)) }
            .buttonStyle(CircleButtonStyle(size: Height.h36))
        .help("New Agent ⌘N")
        .accessibilityLabel("New Agent")
        .popover(isPresented: $workspace.newAgentShown, arrowEdge: .bottom) {
            NewAgentForm(daemon: daemon, workspace: workspace)
        }
    }
}

private struct NewAgentForm: View {
    let daemon: Daemon
    let workspace: Workspace
    /// Which agent: "claude", "codex", "shell", or "acp:<id>" for an ACP agent.
    @AppStorage("newAgent.pick") private var pick = "claude"
    @AppStorage("newAgent.chat") private var chat = true
    /// Claude's model ("": its default).
    @AppStorage("newAgent.model") private var model = ""

    /// The model picked, or Claude's default while Claude doesn't offer that one. The saved pick is left alone.
    private var usableModel: String { daemon.models.contains { $0.id == model } ? model : "" }

    /// The pick, or Claude Code while an ACP agent it names isn't there (removed, or not installed). The saved
    /// pick is left alone: the agent list may simply not have arrived yet.
    private var usable: String {
        guard pick.hasPrefix("acp:") else { return pick }
        return daemon.agents.first { "acp:\($0.id)" == pick }?.found != nil ? pick : "claude"
    }

    private var agent: Agent {
        switch usable {
        case "codex": .codex
        case "shell": .shell
        case _ where pick.hasPrefix("acp:"): .acp
        default: .claude
        }
    }

    private var acp: AcpAgent? { daemon.agents.first { "acp:\($0.id)" == usable } }
    private var agentName: String { acp?.name ?? agent.name }
    @State private var prompt = ""
    @State private var folder: UInt32?
    @State private var starting = false
    @State private var failure: String?
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            if agent != .shell {
                TextField("What should \(agentName) do?", text: $prompt, axis: .vertical)
                    .lineLimit(4, reservesSpace: true)
                    .focused($promptFocused)
                    .quietField(multiline: true)
            }
            VStack(spacing: 0) {
                row("Agent") { agentMenu }
                if agent == .claude {
                    row("Open as") {
                        ChoiceTrack("Open as", options: [.init(id: "chat", name: "Chat"), .init(id: "terminal", name: "Terminal")],
                                    chosen: chat ? "chat" : "terminal") { chat = $0 == "chat" }
                            .fixedSize()
                    }
                    row("Model") {
                        MenuPicker("Model",
                                   options: [.init(id: "", name: "Claude’s default", detail: daemon.models.first { $0.id == daemon.defaultModel }?.name ?? "As set in Claude Code")]
                                       + daemon.models.map { .init(id: $0.id, name: $0.name, detail: $0.detail) },
                                   chosen: usableModel) { model = $0 }
                    }
                }
                row("Folder") {
                    MenuPicker("Folder", options: daemon.folders.map { .init(id: "\($0.id)", name: $0.name, detail: ($0.path as NSString).abbreviatingWithTildeInPath) },
                               chosen: folder.map { "\($0)" } ?? "") { folder = UInt32($0) }
                }
            }
            .labelsHidden()
            if let path = daemon.folders.first(where: { $0.id == folder })?.path {
                Text(failure ?? "Runs in \((path as NSString).abbreviatingWithTildeInPath)." + how)
                    .nightText(.footnote)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
            HStack(spacing: Space.s8) {
                Spacer()
                Button("Cancel") { workspace.newAgentShown = false }
                    .quietButton()
                    .keyboardShortcut(.cancelAction)
                Button("Start", action: start)
                .prominentButton()
                .help("Start ⌘↩")
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(folder == nil || starting)
            }
        }
        .nightText(.body)
        .padding(Space.s16)
        .frame(width: 420)
        .task { await daemon.request(.findModels) }
        .onAppear {
            folder = workspace.newAgentFolder
                ?? daemon.sessions.first { $0.id == workspace.selected }?.folder
                ?? daemon.folders.first { $0.id == workspace.folder }?.id
                ?? daemon.folders.first?.id
            workspace.newAgentFolder = nil
            if let p = workspace.newAgentPrompt { prompt = p }
            workspace.newAgentPrompt = nil
            promptFocused = true
        }
        .onChange(of: workspace.newAgentPrompt) {
            if let p = workspace.newAgentPrompt { prompt = p; workspace.newAgentPrompt = nil }
        }
    }

    /// Every agent: Claude Code and Codex, the ACP agents (one not installed says so and can't be picked), a
    /// terminal, and adding one.
    private var agentMenu: some View {
        var options: [MenuPicker.Option] = [
            .init(id: "claude", name: "Claude Code", detail: "Chat or terminal"),
            .init(id: "codex", name: "Codex", detail: "Terminal"),
        ]
        options += daemon.agents.map { a in
            .init(id: "acp:\(a.id)", name: a.name, detail: a.found == nil ? "Not installed" : "Chat, over ACP", enabled: a.found != nil)
        }
        options.append(.init(id: "shell", name: "Terminal", detail: "Your shell", group: 1))
        return MenuPicker("Agent", options: options, chosen: usable, action: (label: "Add an Agent…", run: {
            workspace.newAgentShown = false
            SettingsView.show("Agents")
        })) { pick = $0 }
    }

    /// How it runs, after where.
    private var how: String {
        switch agent {
        case .claude: chat ? " As a chat; it stays a chat." : " In a terminal; it stays a terminal."
        case .acp: " As a chat, over ACP."
        default: ""
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack(spacing: Space.s8) {
            Text(label)
            Spacer()
            control()
        }
        .frame(height: 34)
    }

    private func start() {
        guard let folder, !starting else { return }
        starting = true
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let reply = await daemon.request(.newSession(folder: folder, agent: agent, prompt: text.isEmpty || agent == .shell ? nil : text,
                                                         chat: (agent == .claude && chat) || agent == .acp, acp: acp?.id,
                                                         model: agent == .claude && !usableModel.isEmpty ? usableModel : nil, cols: 100, rows: 30))
            starting = false
            switch reply {
            case let .sessionChanged(s):
                workspace.open(s.id)
                workspace.newAgentShown = false
            case let .error(message): failure = message
            default: failure = "Nightkite’s core didn’t answer"
            }
        }
    }
}
