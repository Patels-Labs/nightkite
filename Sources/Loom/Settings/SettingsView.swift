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
        case general = "General", agents = "Agents", shortcuts = "Shortcuts", about = "About"

        var title: String { rawValue }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .agents: "terminal"
            case .shortcuts: "command"
            case .about: "info.circle"
            }
        }

        /// The page's tile colour (system greys and colours, as in System Settings).
        var tile: Color {
            switch self {
            case .general: Color(nsColor: .systemGray)
            case .agents: Color(nsColor: .systemPurple)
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
                content(p)
            }
        }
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
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text(p.rawValue)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back to \(p.rawValue)")
                .padding(.trailing, Space.s4)
            }
        } else {
            SettingsTitle(p.rawValue)
        }
    }

    @ViewBuilder private func content(_ p: Page) -> some View {
        switch (p, p == page ? sub : nil) {
        case (.about, .acknowledgements?): AcknowledgementsPage()
        case (.about, .ours?): OursPage(daemon: daemon)
        case (.general, _): GeneralPage(daemon: daemon)
        case (.agents, _): AgentsPage()
        case (.shortcuts, _): ShortcutsPage().disabled(page != .shortcuts)  // a hidden page stops listening
        case (.about, nil): AboutPage(daemon: daemon) { s in withAnimation(Motion.quick.animation) { sub = s } }
        }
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
    @AppStorage(AppIcon.key) private var icon = ""
    @AppStorage(Intro.soundKey) private var introSound = true
    @State private var login = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        SettingsGroup(title: "Appearance") {
            SettingsRow(label: "Theme") {
                Picker("Theme", selection: $theme) {
                    ForEach(Appearance.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
            }
            SettingsRow(label: "App icon", detail: "The Dock shows it while Loom is open") {
                IconPicker(selection: Binding(get: { AppIcon(rawValue: icon) ?? .bundled }, set: { icon = $0.rawValue }))
            }
            .padding(.vertical, Space.s8)
        }
        .onChange(of: theme) { Appearance.apply() }
        .onChange(of: icon) { AppIcon.apply() }

        SettingsGroup(title: "Sessions", foot: "Archived sessions stay searchable. Loom never deletes a session unless you do.") {
            SettingsRow(label: "Archive after", detail: "Days without activity, for sessions that aren’t running") {
                Picker("Archive after", selection: Binding(get: { daemon.archiveAfter }, set: { days in
                    Task { await daemon.request(.setArchiveAfter(days: days)) }
                })) {
                    ForEach([UInt32(3), 7, 14, 30], id: \.self) { Text("\($0) days").tag($0) }
                    Divider()
                    Text("Never").tag(UInt32(0))
                }
                .labelsHidden().controlSize(.small).fixedSize()
            }
        }

        SettingsGroup(title: "Startup", foot: loginError ?? "") {
            SettingsRow(label: "Open Loom at login", detail: login == .requiresApproval ? "Waiting for you to allow it in System Settings" : "") {
                if login == .requiresApproval {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(QuietCapsuleButtonStyle.small)
                }
                Toggle("Open Loom at login", isOn: Binding(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
                    .toggleStyle(.switch).labelsHidden()
            }
            SettingsRow(label: "Opening sound", detail: "With the light, when Loom opens for the first time") {
                Toggle("Opening sound", isOn: $introSound).toggleStyle(.switch).labelsHidden()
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
        AppIcon.apply()  // the Dock's icon follows the theme too
    }
}

/// The app icons Loom ships. The Dock shows the chosen one while Loom runs, light or dark as the app is; Finder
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

    /// The icon as macOS draws it in `dark` or light, decoded once and kept, so switching never waits on a decode.
    /// The build renders each from its `.icon` (IconPreviews/); here it's set on the Dock's grid: 824 of 1024,
    /// with the Dock's soft shadow.
    @MainActor func image(dark: Bool) -> NSImage? {
        let key = "\(rawValue)-\(dark ? "Dark" : "Default")"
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

    /// Sets the Dock's icon. The bundle's own icon under Auto is left to macOS (it follows the Mac's appearance and
    /// icon style); otherwise the chosen icon, in the app's appearance.
    @MainActor static func apply() {
        if chosen == bundled && NSApp.appearance == nil {
            NSApp.applicationIconImage = nil
        } else {
            NSApp.applicationIconImage = chosen.image(dark: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        }
    }
}

/// The icons as tiles, one ring moving to the chosen one; each drawn light or dark as the window is.
struct IconPicker: View {
    @Binding var selection: AppIcon
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: Space.s12) {
            ForEach(AppIcon.allCases, id: \.self) { icon in
                let on = icon == selection
                Button { selection = icon } label: {
                    VStack(spacing: Space.s4) {
                        Group {
                            if let image = icon.image(dark: scheme == .dark) { Image(nsImage: image).resizable() } else { Color.secondary.opacity(0.2) }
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

struct AgentsPage: View {
    struct Found: Equatable, Sendable { let path: String; let version: String }
    /// What was found, kept while the app runs: looking means starting a login shell per agent.
    @MainActor private static var cache: [Agent: Found?] = [:]
    @State private var found: [Agent: Found?] = Self.cache

    var body: some View {
        SettingsGroup(title: "Installed", foot: "Loom finds agents on your PATH, as the shell it starts them in sees it. Each agent signs in and manages its own branches.") {
            ForEach([Agent.claude, .codex], id: \.self) { agent in
                if let chosen = Daemon.shared.agentPaths[agent] {
                    SettingsRow(label: agent.name, detail: (chosen as NSString).abbreviatingWithTildeInPath + ", chosen") {
                        Button("Use PATH") { Task { await Daemon.shared.request(.setAgentPath(agent: agent, path: nil)) } }
                            .buttonStyle(QuietCapsuleButtonStyle.small)
                    }
                } else {
                    SettingsRow(label: agent.name, detail: detail(agent)) {
                        if case let found?? = found[agent] { mono(found.version) } else if case .some(nil) = found[agent] {
                            Button("Choose…") { Task { _ = await Recovery.choose(agent) } }
                                .buttonStyle(QuietCapsuleButtonStyle.small)
                        }
                    }
                }
            }
        }
        .task { if found.count < 2 { await detect() } }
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
                Picker("Keys like", selection: Binding(get: { shortcuts.preset ?? .loom }, set: { shortcuts.preset = $0 })) {
                    ForEach(Keymap.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().controlSize(.small).fixedSize()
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
            SettingsRow(label: "Acknowledgements", detail: "The open-source work inside Loom") {
                Button("Open") { open(.acknowledgements) }.buttonStyle(QuietCapsuleButtonStyle.small)
            }
            SettingsRow(label: "Made for Loom", detail: "Loom’s own core and libraries: loomd, Shuttle, LoomKit") {
                Button("Open") { open(.ours) }.buttonStyle(QuietCapsuleButtonStyle.small)
            }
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
        SettingsGroup(title: "What they use", foot: "Built into loomd along with them.") {
            ForEach(Self.crates.filter { !$0.direct }, id: \.name) { link($0.name, $0.license, $0.url, compact: true) }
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

    private func link(_ name: String, _ detail: String, _ url: String, compact: Bool = false) -> some View {
        Button { if let u = URL(string: url) { NSWorkspace.shared.open(u) } } label: {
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

    var body: some View {
        SettingsGroup(title: "loomd · the core",
                      foot: "A small Rust program that owns every terminal and agent. It keeps running when the window closes, the app updates or crashes, so agents carry on; Loom reconnects to it.") {
            SettingsRow(label: "Status") { mono(daemon.pid.map { "running · pid \($0)" } ?? "not connected") }
            SettingsRow(label: "Protocol") { mono("version \(Wire.protocolVersion)") }
            SettingsRow(label: "Socket", detail: "Only your user can connect") {
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Daemon.socket)]) }
                    .buttonStyle(QuietCapsuleButtonStyle.small)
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
