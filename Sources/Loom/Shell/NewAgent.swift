import LoomKit
import Shuttle
import SwiftUI

/// The toolbar's primary action (⌘N). Opens a glass popover to start an agent in a folder.
struct NewAgentButton: View {
    let daemon: Daemon
    @Bindable var workspace: Workspace

    var body: some View {
        Button { workspace.newAgentShown.toggle() } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: Height.h36, height: Height.h36)
                .background(Ink.ink.color, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
                    .textFieldStyle(.plain)
                    .lineLimit(4, reservesSpace: true)
                    .focused($promptFocused)
                    .padding(.horizontal, Space.s12)
                    .padding(.vertical, Space.s8)
                    .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            }
            VStack(spacing: 0) {
                row("Agent") { agentMenu }
                if agent == .claude {
                    row("Open as") {
                        Picker("Open as", selection: $chat) {
                            Text("Chat").tag(true)
                            Text("Terminal").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                row("Folder") {
                    Picker("Folder", selection: $folder) {
                        ForEach(daemon.folders) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .labelsHidden()
            if let path = daemon.folders.first(where: { $0.id == folder })?.path {
                Text(failure ?? "Runs in \((path as NSString).abbreviatingWithTildeInPath)." + how)
                    .loomText(.footnote)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
            HStack(spacing: Space.s8) {
                Spacer()
                Button("Cancel") { workspace.newAgentShown = false }
                    .buttonStyle(QuietCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Start", action: start)
                .buttonStyle(ProminentButtonStyle())
                .help("Start ⌘↩")
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(folder == nil || starting)
            }
        }
        .loomText(.body)
        .padding(Space.s16)
        .frame(width: 420)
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

    /// Every agent: Claude Code and Codex, the ACP agents (one not installed says so), a terminal, adding one.
    private var agentMenu: some View {
        Menu {
            item("claude", "Claude Code", note: "Chat or terminal")
            item("codex", "Codex", note: "Terminal")
            ForEach(daemon.agents) { a in
                item("acp:\(a.id)", a.name, note: a.found == nil ? "Not installed" : "Chat, over ACP", off: a.found == nil)
            }
            Divider()
            item("shell", "Terminal", note: "Your shell")
            Divider()
            Button("Add an Agent…") {
                workspace.newAgentShown = false
                SettingsView.show("Agents")
            }
        } label: {
            Text(agentName)
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Agent, \(agentName)")
    }

    private func item(_ key: String, _ name: String, note: String, off: Bool = false) -> some View {
        Button { pick = key } label: {
            if usable == key { Label("\(name) · \(note)", systemImage: "checkmark") } else { Text("\(name) · \(note)") }
        }
        .disabled(off)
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
                                                         chat: (agent == .claude && chat) || agent == .acp, acp: acp?.id, cols: 100, rows: 30))
            starting = false
            switch reply {
            case let .sessionChanged(s):
                workspace.open(s.id)
                workspace.newAgentShown = false
            case let .error(message): failure = message
            default: failure = "Loom’s core didn’t answer"
            }
        }
    }
}
