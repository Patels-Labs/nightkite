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
        .keyboardShortcut("n")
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
    @AppStorage("newAgent.agent") private var agent: Agent = .claude
    @AppStorage("newAgent.chat") private var chat = true
    @State private var prompt = ""
    @State private var folder: UInt32?
    @State private var starting = false
    @State private var failure: String?
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            if agent != .shell {
                TextField("What should \(agent.name) do?", text: $prompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(4, reservesSpace: true)
                    .focused($promptFocused)
                    .padding(.horizontal, Space.s12)
                    .padding(.vertical, Space.s8)
                    .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            }
            VStack(spacing: 0) {
                row("Agent") {
                    Picker("Agent", selection: $agent) {
                        ForEach([Agent.claude, .codex, .shell], id: \.self) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                }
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
                Text(failure ?? "Runs in \((path as NSString).abbreviatingWithTildeInPath)." + (agent == .claude ? " You can switch between chat and terminal between turns; it’s the same session." : ""))
                    .loomText(.footnote)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
            HStack(spacing: Space.s8) {
                Spacer()
                Button("Cancel") { workspace.newAgentShown = false }
                    .buttonStyle(QuietCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(action: start) {
                    HStack(spacing: 6) { Text("Start"); Text("⌘↩").font(.system(size: 11, design: .monospaced)).opacity(0.75) }
                }
                .buttonStyle(ProminentButtonStyle())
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
                                                         chat: agent == .claude && chat, cols: 100, rows: 30))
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
