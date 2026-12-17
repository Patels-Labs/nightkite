import AppKit
import LoomKit
import ServiceManagement
import Shuttle
import SwiftUI

/// Settings (⌘,): LoomKit's settings window: pages on the left, on glass; each page's groups of rows on the right.
struct SettingsView: View {
    @State private var daemon = Daemon.shared
    @State private var workspace = Workspace.shared
    @State private var page = Snapshot.settings.flatMap { Page(rawValue: String($0.split(separator: "/").first ?? "")) } ?? .general
    /// A page inside About (Acknowledgements, Made for Loom), or none.
    @State private var sub: Sub? = Snapshot.settings.flatMap { $0.split(separator: "/").dropFirst().first.flatMap { Sub(rawValue: String($0)) } }

    /// Opens it (⌘,), on a page if one was asked for (`Page/Sub`).
    @MainActor static func show(_ page: String? = nil) {
        if let page { Workspace.shared.settingsPage = page }
        SettingsWindow.show(title: "Loom Settings") { SettingsView() }
    }

    enum Page: String, CaseIterable, SettingsPage {
        case general = "General", agents = "Agents", relay = "Relay", shortcuts = "Shortcuts", about = "About"

        var title: String { rawValue }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .agents: "terminal"
            case .relay: "iphone.radiowaves.left.and.right"
            case .shortcuts: "command"
            case .about: "info.circle"
            }
        }

        /// The page's tile colour (system greys and colours, as in System Settings).
        var tile: Color {
            switch self {
            case .general: Color(nsColor: .systemGray)
            case .agents: Color(nsColor: .systemPurple)
            case .relay: Color(nsColor: .systemBlue)
            case .shortcuts: Color(nsColor: .systemPink)
            case .about: Color(nsColor: .systemIndigo)
            }
        }
    }

    enum Sub: String { case acknowledgements = "Acknowledgements", ours = "Made for Loom" }

    var body: some View {
        SettingsLayout(selection: Binding(get: { page }, set: { page = $0; sub = nil })) { p in
            VStack(alignment: .leading, spacing: 18) {
                header(p)
                // Stacked, so a page coming in sits where the one leaving was, not under it.
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 18) { content(p) }
                }
            }
        }
        .tint(Ink.ink.color)  // native controls in the picked accent
        // Opened to a page from elsewhere (the core-restarted note's Details).
        .onChange(of: workspace.settingsPage, initial: true) {
            guard let want = workspace.settingsPage else { return }
            let parts = want.split(separator: "/").map(String.init)
            if let p = parts.first.flatMap(Page.init) { page = p }
            sub = parts.dropFirst().first.flatMap(Sub.init)
            workspace.settingsPage = nil
        }
    }

    @ViewBuilder private func header(_ p: Page) -> some View {
        if let sub, p == page {
            SettingsTitle(sub.rawValue) {
                Button { withAnimation(Motion.quick.animation) { self.sub = nil } } label: {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                        .frame(width: Height.h28, height: Height.h28)
                        .background(Color.primary.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(GlyphButtonStyle())
                .keyboardShortcut(.cancelAction)
                .help("Back to \(p.rawValue)")
                .accessibilityLabel("Back to \(p.rawValue)")
                .padding(.trailing, Space.s4)
            }
        } else {
            SettingsTitle(p.rawValue)
        }
    }

    @ViewBuilder private func content(_ p: Page) -> some View {
        switch (p, p == page ? sub : nil) {
        case (.about, .acknowledgements?): AcknowledgementsPage().transition(Self.push)
        case (.about, .ours?): OursPage(daemon: daemon).transition(Self.push)
        case (.general, _): GeneralPage(daemon: daemon)
        case (.agents, _): AgentsPage()
        case (.relay, _): RelayPage(daemon: daemon)
        case (.shortcuts, _): ShortcutsPage().disabled(page != .shortcuts)  // a hidden page stops listening
        case (.about, nil): AboutPage(daemon: daemon) { s in withAnimation(.easeOut(duration: 0.18)) { sub = s } }.transition(Self.back)
        }
    }

    /// `page.switch`, sideways: the page you open comes in from the trailing side, 8 pt, over 180 ms; going back,
    /// the other way. The old one leaves at once (60 ms).
    static var push: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(x: Motion.reduced ? 0 : 8)).animation(.easeOut(duration: 0.18).delay(0.06)),
                    removal: .opacity.animation(.easeOut(duration: 0.06)))
    }
    static var back: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(x: Motion.reduced ? 0 : -8)).animation(.easeOut(duration: 0.18).delay(0.06)),
                    removal: .opacity.animation(.easeOut(duration: 0.06)))
    }
}

// MARK: - Rows

/// A value in the system mono, quiet: a path, a version.
private func mono(_ s: String) -> some View {
    Text(s).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
}

// MARK: - General

private struct GeneralPage: View {
    let daemon: Daemon
    @AppStorage(Appearance.key) private var theme = Appearance.auto.rawValue
    @AppStorage(WindowTint.key) private var tint = WindowTint.glass.rawValue
    @AppStorage(AppIcon.key) private var icon = ""
    @AppStorage(Intro.soundKey) private var introSound = true
    @State private var login = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        SettingsGroup(title: "Appearance") {
            SettingsRow(label: "Theme") {
                ChoiceTrack("Theme", options: Appearance.allCases.map { .init(id: $0.rawValue, name: $0.rawValue) }, chosen: theme) { theme = $0 }
                    .fixedSize()
            }
            SettingsRow(label: "Window", detail: "How much of the desktop shows through") {
                ChoiceTrack("Window", options: WindowTint.allCases.map { .init(id: $0.rawValue, name: $0.rawValue) }, chosen: tint) { tint = $0 }
                    .fixedSize()
            }
            SettingsRow(label: "Accent colour") { AccentPicker() }
            SettingsRow(label: "App icon", detail: "The Dock shows it while Loom is open") {
                IconPicker(selection: Binding(get: { AppIcon(rawValue: icon) ?? .bundled }, set: { icon = $0.rawValue }))
            }
            .padding(.vertical, Space.s8)
        }
        .onChange(of: theme) { Appearance.apply() }
        .onChange(of: icon) { AppIcon.apply() }

        SettingsGroup(title: "Sessions", foot: "Archived sessions stay searchable. Loom never deletes a session unless you do.") {
            SettingsRow(label: "Archive after", detail: "Days without activity, for sessions that aren’t running") {
                SettingsPicker(title: "Archive after",
                               options: [3, 7, 14, 30].map { .init(id: "\($0)", name: "\($0) days", detail: "") }
                                   + [.init(id: "0", name: "Never", detail: "Sessions stay until you archive them")],
                               chosen: "\(daemon.archiveAfter)") { id in
                    Task { await daemon.request(.setArchiveAfter(days: UInt32(id) ?? 7)) }
                }
            }
        }

        SettingsGroup(title: "Startup", foot: loginError ?? "") {
            SettingsRow(label: "Open Loom at login", detail: login == .requiresApproval ? "Waiting for you to allow it in System Settings" : "") {
                if login == .requiresApproval {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(QuietCapsuleButtonStyle.small)
                }
                LoomSwitch("Open Loom at login", isOn: Binding(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
            }
            SettingsRow(label: "Opening sound", detail: "With the light, when Loom opens for the first time") {
                LoomSwitch("Opening sound", isOn: $introSound)
            }
            SettingsRow(label: "Welcome", detail: "The opening and the first steps, as on first launch") {
                Button("Show Again") { Welcome.shared.replay() }.buttonStyle(QuietCapsuleButtonStyle.small)
            }
        }
        // It can change in System Settings while this is open.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login = SMAppService.mainApp.status }
        .onAppear { login = SMAppService.mainApp.status }
        .onReceive(SettingsWindow.reopened) { _ in login = SMAppService.mainApp.status }  // changed in System Settings meanwhile
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "macOS didn’t allow it: \(error.localizedDescription)"
        }
        login = SMAppService.mainApp.status
    }
}

/// Light, Dark, or the Mac's own.
enum Appearance: String, CaseIterable {
    case light = "Light", dark = "Dark", auto = "Auto"
    static let key = "theme"

    @MainActor static func apply() {
        let saved = Appearance(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
        NSApp.appearance = switch saved {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .auto: nil
        }
    }
}

/// The app icons Loom ships, the same in light and dark. The Dock shows the chosen one while Loom runs; Finder
/// keeps the bundle's own, since changing that would mean writing into the signed app.
enum AppIcon: String, CaseIterable {
    case loom = "Loom", preview = "LoomPreview", dev = "LoomDev"
    static let key = "appIcon"

    var name: String {
        switch self {
        case .loom: "Loom"
        case .preview: "Preview"
        case .dev: "Dev"
        }
    }

    /// The icon this build was made with.
    static var bundled: AppIcon { AppIcon(rawValue: Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String ?? "") ?? .loom }

    /// The icon as macOS draws it, decoded once and kept, so switching never waits on a decode. The build renders
    /// each from its `.icon` (IconPreviews/); here it's set on the Dock's grid: 824 of 1024, with the Dock's soft shadow.
    @MainActor var image: NSImage? {
        let key = rawValue
        if let cached = Self.cache[key] { return cached }
        guard let url = Bundle.main.url(forResource: key, withExtension: "png", subdirectory: "IconPreviews"),
              let art = NSImage(contentsOf: url) else { return Bundle.main.image(forResource: rawValue) }
        let side = 512.0, inset = side * 100 / 1024
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.3)
        shadow.shadowOffset = NSSize(width: 0, height: -side * 10 / 1024)
        shadow.shadowBlurRadius = side * 20 / 1024
        shadow.set()
        art.draw(in: NSRect(x: inset, y: inset, width: side - 2 * inset, height: side - 2 * inset))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: side / 2, height: side / 2))
        image.addRepresentation(rep)
        Self.cache[key] = image
        return image
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor static var chosen: AppIcon { AppIcon(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? bundled }

    /// Sets the Dock's icon: the bundle's own is left to macOS (it keeps the Mac's icon style), another is drawn.
    @MainActor static func apply() {
        NSApp.applicationIconImage = chosen == bundled ? nil : chosen.image
    }
}

/// The icons as tiles, one ring moving to the chosen one.
struct IconPicker: View {
    @Binding var selection: AppIcon

    var body: some View {
        HStack(spacing: Space.s12) {
            ForEach(AppIcon.allCases, id: \.self) { icon in
                let on = icon == selection
                Button { selection = icon } label: {
                    VStack(spacing: Space.s4) {
                        Group {
                            if let image = icon.image { Image(nsImage: image).resizable() } else { Color.secondary.opacity(0.2) }
                        }
                        .frame(width: 44, height: 44)
                        .padding(3)
                        .selectionRingItem(icon)
                        Text(icon.name).font(.system(size: 11)).foregroundStyle(on ? .primary : .secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(icon.name) icon")
                .accessibilityAddTraits(on ? [.isSelected] : [])
            }
        }
        .selectionRing(selection, cornerRadius: 13, lineWidth: 2)
        .animation(Motion.quick.animation, value: selection)
    }
}

// MARK: - Agents

/// An ACP agent: where it is and how it runs; one not installed says how to get it; one you added can go.
private struct AcpRow: View {
    let agent: AcpAgent
    @State private var showing = false

    var body: some View {
        SettingsRow(label: agent.name, detail: (agent.found.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? (agent.custom ? agent.command : "Not found")) + " · chat, over ACP") {
            if agent.custom {
                Button("Remove") { Task { await Daemon.shared.request(.removeAgent(id: agent.id)) } }
                    .buttonStyle(QuietCapsuleButtonStyle.small)
                    .accessibilityLabel("Remove \(agent.name)")
            } else if agent.found == nil, let install = agent.install {
                Button("How to Install") { showing = true }
                    .buttonStyle(QuietCapsuleButtonStyle.small)
                    .popover(isPresented: $showing, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: Space.s8) {
                            Text("Install \(agent.name)").loomText(.headline)
                            Text("Run this in a terminal, then come back here:").loomText(.footnote).foregroundStyle(.secondary)
                            Text(install).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                .padding(Space.s8)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                            HStack {
                                Spacer()
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(install, forType: .string)
                                }
                                .buttonStyle(QuietCapsuleButtonStyle.small)
                            }
                        }
                        .padding(Space.s16)
                        .frame(width: 380)
                    }
            }
        }
    }
}

/// Adding an ACP agent: a name, and the line that starts it in ACP mode.
private struct AddAgentSheet: View {
    let done: () -> Void
    @State private var name = ""
    @State private var command = ""
    @State private var failure: String?
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            Text("Add an Agent").loomText(.headline)
            Text("Any agent that speaks ACP. Loom starts it in your login shell, in the session’s folder.").loomText(.footnote).foregroundStyle(.secondary)
            TextField("Name", text: $name, prompt: Text(verbatim: "OpenCode"))
            TextField("Command", text: $command, prompt: Text(verbatim: "opencode acp")).font(.system(size: 12, design: .monospaced))
            if let failure { Text(failure).loomText(.footnote).foregroundStyle(.red) }
            HStack(spacing: Space.s8) {
                Spacer()
                Button("Cancel", action: done).buttonStyle(QuietCapsuleButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Add", action: add).buttonStyle(ProminentButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(adding || name.trimmingCharacters(in: .whitespaces).isEmpty || command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .loomText(.body)
        .padding(Space.s20)
        .frame(width: 420)
    }

    private func add() {
        adding = true
        Task {
            defer { adding = false }
            switch await Daemon.shared.request(.addAgent(name: name, command: command)) {
            case .agents: done()
            case let .error(message): failure = message
            default: failure = "Loom’s core didn’t answer"
            }
        }
    }
}

struct AgentsPage: View {
    struct Found: Equatable, Sendable { let path: String; let version: String }
    /// What was found, kept while the app runs: looking means starting a login shell per agent.
    @MainActor private static var cache: [Agent: Found?] = [:]
    @State private var found: [Agent: Found?] = Self.cache
    @State private var adding = false

    var body: some View {
        SettingsGroup(title: "Installed", foot: "Loom finds agents on your PATH, as the shell it starts them in sees it. Each agent signs in and manages its own branches.") {
            ForEach([Agent.claude, .codex], id: \.self) { agent in
                if let chosen = Daemon.shared.agentPaths[agent] {
                    SettingsRow(label: agent.name, detail: (chosen as NSString).abbreviatingWithTildeInPath + ", chosen") {
                        Button("Use PATH") { Task { await Daemon.shared.request(.setAgentPath(agent: agent, path: nil)) } }
                            .buttonStyle(QuietCapsuleButtonStyle.small)
                    }
                } else {
                    SettingsRow(label: agent.name, detail: detail(agent) + (agent == .claude ? " · chat or terminal" : " · terminal")) {
                        if case let found?? = found[agent] { mono(found.version) } else if case .some(nil) = found[agent] {
                            Button("Choose…") { Task { _ = await Recovery.choose(agent) } }
                                .buttonStyle(QuietCapsuleButtonStyle.small)
                        }
                    }
                }
            }
            ForEach(Daemon.shared.agents.filter { !$0.custom }) { a in AcpRow(agent: a) }
        }
        SettingsGroup(title: "Other Agents", foot: "ACP agents chat in Loom like Claude does: steps, plans and permission prompts. GitHub Copilot, Cursor, Kiro, Goose and more speak it.") {
            ForEach(Daemon.shared.agents.filter(\.custom)) { a in AcpRow(agent: a) }
            SettingsRow(label: "Add an Agent", detail: "Any ACP agent: its name and the command that starts it") {
                Button("Add…") { adding = true }.buttonStyle(QuietCapsuleButtonStyle.small)
            }
        }
        .sheet(isPresented: $adding) { AddAgentSheet { adding = false } }
        .task { if found.count < 2 { await detect() } }
        .task { await Daemon.shared.request(.findAgents) }
        .onReceive(SettingsWindow.reopened) { _ in Task { await detect() } }  // installed or moved meanwhile
    }

    private func detail(_ agent: Agent) -> String {
        switch found[agent] {
        case nil: "Looking…"
        case .some(nil): "Not found"
        case let .some(f?): f.path
        }
    }

    private func detect() async {
        await withTaskGroup(of: (Agent, Found?).self) { group in
            for (agent, command) in [(Agent.claude, "claude"), (.codex, "codex")] {
                group.addTask { (agent, await Self.find(command)) }
            }
            for await (agent, f) in group {
                found[agent] = f
                Self.cache[agent] = f
            }
        }
    }

    /// Its path and `--version`, in the shell loomd starts agents in (`$SHELL -l -i -c`).
    nonisolated static func find(_ command: String) async -> Found? {
        let out = await shell("p=$(command -v \(command)) && echo \"$p\" && \"$p\" --version 2>/dev/null | head -1")
        let lines = out.split(separator: "\n").map(String.init)
        // An alias or function prints its definition, not a path: count only a real file.
        guard let path = lines.first(where: { $0.hasPrefix("/") }) else { return nil }
        let version = lines.drop { $0 != path }.dropFirst().first.map(Self.version) ?? ""
        return Found(path: (path as NSString).abbreviatingWithTildeInPath, version: version)
    }

    /// "2.1.4 (Claude Code)" → "2.1.4".
    nonisolated private static func version(_ line: String) -> String {
        line.split(separator: " ").first { $0.first?.isNumber == true }.map(String.init) ?? line
    }

    /// Runs `script` and gives its output; a shell that takes over 5 s (a profile waiting on something) is killed.
    /// Output goes to a file, not a pipe: something a profile starts in the background would hold a pipe open.
    nonisolated static func shell(_ script: String) async -> String {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let file = FileManager.default.temporaryDirectory.appending(path: "loom-agent-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: file) }
                guard FileManager.default.createFile(atPath: file.path, contents: nil), let out = try? FileHandle(forWritingTo: file) else {
                    return done.resume(returning: "")
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
                p.arguments = ["-l", "-i", "-c", script]
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                let exited = DispatchSemaphore(value: 0)
                p.terminationHandler = { _ in exited.signal() }
                guard (try? p.run()) != nil else { return done.resume(returning: "") }
                if exited.wait(timeout: .now() + 5) == .timedOut {
                    kill(p.processIdentifier, SIGKILL)  // an interactive shell may ignore SIGTERM
                    exited.wait()
                }
                try? out.close()
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                done.resume(returning: text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}

// MARK: - Shortcuts

private struct ShortcutsPage: View {
    @State private var shortcuts = Shortcuts.shared

    var body: some View {
        SettingsGroup(foot: "A preset moves the commands another editor has its own keys for (quick open, source control) onto those keys. The rest are Loom’s own.") {
            SettingsRow(label: "Keys like") {
                SettingsPicker(title: "Keys like", options: Keymap.allCases.map { .init(id: $0.rawValue, name: $0.rawValue, detail: "") },
                               chosen: (shortcuts.preset ?? .loom).rawValue) { id in
                    if let k = Keymap.allCases.first(where: { $0.rawValue == id }) { shortcuts.preset = k }
                }
            }
        }
        SettingsGroup(title: "Agents") {
            command(.newAgent)
            command(.nextNeedingYou)
            command(.palette)
            command(.search)
            command(.review)
            keys("All agents in the folder", "⌘", "1")
            keys("Tabs", "⌘", "2–9")
            keys("Send a message", "↩")
            keys("Allow what an agent asks, or start one", "⌘", "↩")
        }
        SettingsGroup(title: "Window", foot: "Click a shortcut and press new keys. ⌫ puts back the preset’s, Esc keeps the old one. Every shortcut needs ⌘, ⌃ or ⌥.") {
            command(.closeTab)
            command(.openFolder)
            keys("Settings", "⌘", ",")
        }
    }

    private func command(_ c: Keymap.Command) -> some View {
        SettingsRow(label: c.title) {
            ShortcutRecorder(caps: shortcuts.keys(c).caps,
                             record: { e in Keymap.Keys(event: e).map { shortcuts.set($0, for: c) } ?? false },
                             clear: { shortcuts.reset(c) })  // false: its preset keys are taken
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(c.title)
    }

    private func keys(_ label: String, _ caps: String...) -> some View {
        SettingsRow(label: label) { KeycapRow(caps) }
            .accessibilityLabel("\(label): \(caps.joined(separator: " "))")
    }
}

// MARK: - About

private struct AboutPage: View {
    let daemon: Daemon
    let open: (SettingsView.Sub) -> Void

    var body: some View {
        VStack(spacing: Space.s8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
            Text("Loom").font(.system(size: 20, weight: .semibold))
            Text(Self.version).loomText(.footnote)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Space.s16)

        SettingsGroup(title: "Loom", foot: "Loom is built on ideas from Orca (MIT) and Herdr (Apache-2.0).") {
            NavRow(label: "Acknowledgements", detail: "The open-source work inside Loom") { open(.acknowledgements) }
            NavRow(label: "Made for Loom", detail: "Loom’s own core and libraries: loomd, Shuttle, LoomKit") { open(.ours) }
            SettingsRow(label: "Core") { mono(daemon.pid.map { "loomd running · pid \($0)" } ?? "loomd not connected") }
        }
    }

    /// "Version 0.1.0 (1)".
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "Version \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }
}

/// Every crate built into loomd (generated by scripts/acknowledgements.py), and what else Loom draws on.
private struct AcknowledgementsPage: View {
    struct Crate: Decodable { let name, version, license, url: String; let direct: Bool }
    private static let crates: [Crate] = {
        struct File: Decodable { let crates: [Crate] }
        guard let url = Bundle.main.url(forResource: "Acknowledgements", withExtension: "json"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode(File.self, from: data).crates) ?? []
    }()

    var body: some View {
        Text("Loom couldn’t exist without the people who wrote and shared these. Thank you.")
            .loomText(.footnote).lineSpacing(3).padding(.horizontal, Space.s12)
        SettingsGroup(title: "In Loom’s core", foot: "Rust crates loomd is built on directly.") {
            ForEach(Self.crates.filter(\.direct), id: \.name) { link($0.name, $0.license + " · " + $0.version, $0.url) }
        }
        let rest = Self.crates.filter { !$0.direct }
        VStack(alignment: .leading, spacing: 6) {
            Text("What they use · \(rest.count)").loomText(.headline).padding(.horizontal, Space.s12)
            Flow(spacing: 6) {
                ForEach(rest, id: \.name) { c in
                    Button(c.name) { if let u = URL(string: c.url) { NSWorkspace.shared.open(u) } }
                        .buttonStyle(QuietCapsuleButtonStyle.small)
                        .font(.system(size: 12))
                        .help("\(c.name) \(c.version) · \(c.license)")
                        .accessibilityLabel("\(c.name), \(c.license)")
                        .accessibilityHint("Opens its page in your browser")
                }
            }
            .padding(Space.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
            Text("Built into loomd along with them. Each opens its page; hover one for its licence.").loomText(.footnote).padding(.horizontal, Space.s12)
        }
        SettingsGroup(title: "Resources") {
            link("SF Symbols", "Apple · symbols throughout the app", "https://developer.apple.com/sf-symbols/")
            link("Nerd Fonts", "Prompt icons in terminals, when you have them installed", "https://www.nerdfonts.com")
        }
        SettingsGroup(title: "Ideas", foot: "Loom shares no code with these; it learned from how they work.") {
            link("Orca", "MIT · agent workspaces and the relay", "https://github.com/stablyai/orca")
            link("Herdr", "Apache-2.0 · agent state from hooks and the screen", "https://github.com/herdrdev/herdr")
        }
        SettingsGroup(title: "Works with", foot: "Loom runs them; it doesn’t ship them. Each has its own terms.") {
            link("Claude Code", "Anthropic", "https://claude.com/claude-code")
            link("Codex", "OpenAI", "https://github.com/openai/codex")
        }
    }

    private func link(_ name: String, _ detail: String, _ url: String) -> some View {
        let compact = false
        return Button { if let u = URL(string: url) { NSWorkspace.shared.open(u) } } label: {
            HStack(spacing: Space.s12) {
                Text(name)
                if compact { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                if !compact { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .padding(.horizontal, Space.s12)
            .frame(minHeight: compact ? 28 : 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.sm))
        .accessibilityLabel("\(name), \(detail)")
        .accessibilityHint("Opens its page in your browser")
    }
}

/// Loom's own pieces: what each does and where it lives. loomd, the one that runs, also says how it's doing.
private struct OursPage: View {
    let daemon: Daemon
    @State private var socketCopied = false

    var body: some View {
        SettingsGroup(title: "loomd · the core",
                      foot: "A small Rust program that owns every terminal and agent. It keeps running when the window closes, the app updates or crashes, so agents carry on; Loom reconnects to it.") {
            SettingsRow(label: "Status") { mono(daemon.pid.map { "running · pid \($0)" } ?? "not connected") }
            SettingsRow(label: "Protocol") { mono("version \(Wire.protocolVersion)") }
            SettingsRow(label: "Socket", detail: "Only your user can connect") {
                HStack(spacing: Space.s4) {
                    mono((Daemon.socket as NSString).abbreviatingWithTildeInPath).frame(maxWidth: 220, alignment: .trailing)
                    CopyButton(text: { Daemon.socket }, copied: $socketCopied, help: "Copy the socket’s path")
                }
            }
            SettingsRow(label: "Looking after") {
                let n = daemon.sessions.count
                mono("\(n) \(n == 1 ? "session" : "sessions") in \(daemon.folders.count) \(daemon.folders.count == 1 ? "folder" : "folders")")
            }
        }
        SettingsGroup(title: "What loomd does") {
            role("Terminals", "Runs each shell and agent in a pseudo-terminal, parses it, and sends screens as 12-byte cells")
            role("Agents", "Starts Claude Code and Codex, and follows them through their hooks")
            role("Chat", "Speaks Claude Code’s stream-json, and answers its permission prompts")
            role("Files", "Watches each open folder and its git status")
            role("Search and archive", "Looks through saved conversations; archives quiet sessions, never deletes them")
        }
        SettingsGroup(title: "Libraries", foot: "Each is Loom’s own, kept apart so the app, the core and other apps can share them.") {
            role("loom-proto", "Rust · the wire format: frames and messages, shared by loomd and its tests")
            role("Shuttle", "Swift · the app’s side of the protocol: connects to loomd, or starts it, and keeps screens")
            role("LoomKit", "Swift · the Glass & Motion components: tabs, buttons, surfaces, motion. Its own repository")
        }
    }

    private func role(_ name: String, _ what: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).fontWeight(.medium)
            Text(what).font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s12)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}


/// A settings row that opens a page: the whole row is the button, with a chevron, as in System Settings.
struct NavRow: View {
    let label: String
    let detail: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: Space.s12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                    if !detail.isEmpty { Text(detail).loomText(.footnote) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, Space.s12)
            .frame(minHeight: detail.isEmpty ? 34 : 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(radius: Radius.sm))
        .accessibilityLabel(label)
        .accessibilityHint(detail)
    }
}

/// A setting with a few choices: a quiet chip with the value, opening a popover of choices in a card.
struct SettingsPicker: View {
    struct Option: Identifiable { let id: String; let name: String; let detail: String }
    let title: String
    let options: [Option]
    let chosen: String
    let pick: (String) -> Void
    @State private var open = false
    @State private var closing: Task<Void, Never>?
    /// The pick, shown at once while whoever keeps the setting catches up.
    @State private var picked: String?

    var body: some View {
        let chosen = picked ?? self.chosen
        return MenuChip(help: title, accessibility: "\(title), \(name)", open: open, filled: true, small: true, action: { closing?.cancel(); open.toggle() }) {
            Text(name).contentTransition(.opacity)
        }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ChoicePopover(title) {
                ForEach(options) { o in
                    ChoiceRow(title: o.name, detail: o.detail, chosen: o.id == chosen) {
                        picked = o.id
                        pick(o.id)
                        closing?.cancel()
                        closing = Task { try? await Task.sleep(for: .milliseconds(180)); if !Task.isCancelled { open = false } }
                    }
                }
            }
        }
        .animation(Motion.quick.animation, value: chosen)
        .onChange(of: self.chosen) { picked = nil }
    }

    private var name: String { let c = picked ?? chosen; return options.first { $0.id == c }?.name ?? c }
}

/// Views in rows that wrap, left to right, `spacing` apart.
struct Flow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(proposal.width ?? .infinity, subviews)
        let h = rows.map { r in r.map { subviews[$0].sizeThatFits(.unspecified).height }.max() ?? 0 }
        return CGSize(width: proposal.width ?? rows.map { width($0, subviews) }.max() ?? 0, height: h.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for r in rows(bounds.width, subviews) {
            var x = bounds.minX
            let h = r.map { subviews[$0].sizeThatFits(.unspecified).height }.max() ?? 0
            for i in r {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += h + spacing
        }
    }

    private func width(_ row: [Int], _ subviews: Subviews) -> CGFloat {
        row.map { subviews[$0].sizeThatFits(.unspecified).width }.reduce(0, +) + spacing * CGFloat(max(0, row.count - 1))
    }

    private func rows(_ max: CGFloat, _ subviews: Subviews) -> [[Int]] {
        var rows: [[Int]] = [[]], x: CGFloat = 0
        for i in subviews.indices {
            let w = subviews[i].sizeThatFits(.unspecified).width
            if x > 0, x + w > max { rows.append([]); x = 0 }
            rows[rows.count - 1].append(i)
            x += w + spacing
        }
        return rows
    }
}
