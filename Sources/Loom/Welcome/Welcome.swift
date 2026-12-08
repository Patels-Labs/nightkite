import LoomKit
import Shuttle
import SwiftUI

/// The welcome, once: over the whole main window, after the opening light (`Intro`). A few steps (agents, look,
/// a first folder), each a page that slides in from where you're going. Menu commands wait until it's done.
/// `--snapshot-welcome <step>` shows one step for a snapshot; Settings ▸ General ▸ Show Again replays it all.
@MainActor @Observable final class Welcome {
    static let shared = Welcome()
    static let key = "welcomed"

    enum Step: String, CaseIterable { case hello, bring, keys, agents, look, start }

    var shown: Bool
    private(set) var step: Step
    /// Which way the last step went, for the slide.
    private(set) var forward = true
    /// Other editors' recent projects (nil while looking), and the ones picked to open in Loom.
    private(set) var sources: [EditorProjects]?
    var picked: [String] = []

    private init() {
        if let s = Snapshot.welcome {
            shown = true
            step = Step(rawValue: s) ?? .hello
        } else {
            let override = ProcessInfo.processInfo.environment["LOOM_INTRO"]
            shown = override != "0" && !Intro.automated && (override == "1" || !UserDefaults.standard.bool(forKey: Self.key))
            step = .hello
        }
    }

    /// Nothing moves while the opening plays: the window is there (and key) before it can be seen.
    private var still: Bool { Intro.shared.phase == .playing }

    func go(_ to: Step) {
        guard to != step, !still else { return }
        // The direction first, so the page leaving reads it too; the step on the next turn.
        forward = Step.allCases.firstIndex(of: to)! > Step.allCases.firstIndex(of: step)!
        DispatchQueue.main.async { withAnimation(Motion.smooth.animation) { self.step = to } }
    }

    /// Leaving for the app: as unhurried as the opening that began it. The sky lifts away while the app rises into
    /// place beneath it (MainWindow), rather than a quick cut from the bright sky to the dark app.
    static var leave: Animation { Motion.reduced ? Motion.quick.animation : .spring(duration: 0.9, bounce: 0) }

    func next() {
        guard !still else { return }
        if step == .bring { bringPicked() }
        let all = Step.allCases
        if let i = all.firstIndex(of: step), i + 1 < all.count { go(all[i + 1]) } else { finish() }
    }

    func back() {
        let all = Step.allCases
        if let i = all.firstIndex(of: step), i > 0 { go(all[i - 1]) }
    }

    func finish() {
        guard !still else { return }
        UserDefaults.standard.set(true, forKey: Self.key)
        withAnimation(Self.leave) { shown = false }
    }

    /// Looks once, off the main thread. What's listed is each editor's newest six, a folder only under the first
    /// editor that has it; the newest three listed are picked, leaving out folders macOS would ask about
    /// (Desktop, Documents, Downloads, cloud drives, other volumes) and ones already open.
    func look(open: [String]) {
        guard sources == nil, !looking else { return }
        looking = true
        Task {
            let found = await Task.detached { Importers.scan() }.value
            var seen = Set<String>()
            sources = found.compactMap { s in
                let shown = s.folders.filter { !seen.contains($0) }.prefix(6)
                shown.forEach { seen.insert($0) }
                return shown.isEmpty ? nil : EditorProjects(id: s.id, bundleID: s.bundleID, folders: Array(shown))
            }
            looking = false
            // Keys like the editor you came from, when there's just one kind, unless you've already chosen.
            let kinds = Set(found.compactMap { Keymap(editor: $0.id) })
            if UserDefaults.standard.string(forKey: Keymap.key) == nil, kinds.count == 1, let km = kinds.first {
                UserDefaults.standard.set(km.rawValue, forKey: Keymap.key)
            }
            if picked.isEmpty {
                picked = Array((sources ?? []).flatMap(\.folders).filter { !Importers.asks($0) && !open.contains($0) }.prefix(3))
            }
        }
    }
    private var looking = false
    private var bringing = false

    /// Opens what was picked, in order, and shows the first; a folder that's gone (or a file) is passed over.
    /// Each stays picked until it's open, so going back shows what didn't make it.
    private func bringPicked() {
        guard !bringing else { return }
        bringing = true
        Task {
            defer { bringing = false }
            var first: UInt32?
            for path in picked {
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &dir), dir.boolValue else { continue }
                if case let .folderChanged(f) = await Daemon.shared.request(.addFolder(path: path)) {
                    picked.removeAll { $0 == path }
                    if first == nil { first = f.id }
                }
            }
            if let first, Workspace.shared.folder == nil { Workspace.shared.folder = first }
        }
    }

    func replay() {
        forward = true
        step = .hello
        shown = true
        let main = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
        main?.makeFirstResponder(nil)  // typing mustn't reach a terminal under the welcome
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil)
        Intro.shared.replay()
    }
}

struct WelcomeView: View {
    let daemon: Daemon
    @State private var welcome = Welcome.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            WelcomeSky(progress: Double(Welcome.Step.allCases.firstIndex(of: welcome.step) ?? 0) / Double(Welcome.Step.allCases.count - 1))
            // No card: the pages are written straight into the light, the whole window theirs.
            page
                .frame(width: 460)
                .id(welcome.step)
                .transition(slide)
            VStack {
                Spacer()
                footer
            }
        }
        .loomText(.body)
        .contentShape(Rectangle())  // nothing under it takes a click
        .onAppear { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeFirstResponder(nil) }
    }

    @ViewBuilder private var page: some View {
        switch welcome.step {
        case .hello: HelloPage()
        case .bring: BringStep(daemon: daemon)
        case .keys: KeysStep()
        case .agents: AgentsStep()
        case .look: LookStep()
        case .start: StartStep(daemon: daemon)
        }
    }

    /// `page.switch`: the old page out in 60 ms, the new one in over 180 ms (ease-out), drifting from the side
    /// you're heading to, so the motion says which way you went. Its parts then arrive in order (`arrive`).
    private var slide: AnyTransition {
        if reduceMotion { return .opacity }
        let drift = Space.s12
        let insertion = AnyTransition.offset(x: welcome.forward ? drift : -drift).combined(with: .opacity)
            .animation(.easeOut(duration: 0.18))
        let removal = AnyTransition.offset(x: welcome.forward ? -drift : drift).combined(with: .opacity)
            .animation(.easeOut(duration: 0.06))
        return .asymmetric(insertion: insertion, removal: removal)
    }

    private var footer: some View {
        HStack(spacing: Space.s12) {
            Button("Back") { welcome.back() }
                .buttonStyle(QuietCapsuleButtonStyle())
                .opacity(welcome.step == .hello ? 0 : 1)
                .disabled(welcome.step == .hello)
            Dashes(count: Welcome.Step.allCases.count, current: Welcome.Step.allCases.firstIndex(of: welcome.step) ?? 0)
            Spacer()
            if welcome.step != .start {
                Button("Skip") { welcome.finish() }.buttonStyle(QuietCapsuleButtonStyle())
            }
            Button(welcome.step == .start ? "Start Using Loom" : welcome.step == .hello ? "Get Started" : "Continue") { welcome.next() }
                .buttonStyle(ProminentButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
        .padding(Space.s20)
        .animation(Motion.quick.animation, value: welcome.step)
    }
}

/// The welcome's sky: the opening's bloom settles into it. Abstract and in the icon's own colours: deep blue with
/// the orange agent's warmth low in the middle at the first step, cooling to the pale warp blue by the last, as a
/// dawn turns to day. It's the one place Loom shows its own colours (everywhere else, controls take the user's
/// accent): a one-time welcome, not a tool. Hue moves; brightness stays in one range per appearance, so the text
/// written on it reads the same throughout. It drifts slowly, and holds still for Reduce Motion and snapshots.
private struct WelcomeSky: View {
    let progress: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(paused: Motion.reduced || Snapshot.path != nil)) { tl in
            let t = Motion.reduced || Snapshot.path != nil ? 0 : tl.date.timeIntervalSinceReferenceDate
            MeshGradient(width: 3, height: 3, points: points(t), colors: colors)
        }
        .animation(Motion.glide.animation, value: progress)
        .ignoresSafeArea()
    }

    private func points(_ t: Double) -> [SIMD2<Float>] {
        func w(_ s: Double) -> Float { Float(0.06 * sin(t * 0.25 + s)) }
        return [[0, 0], [0.5 + w(0), 0], [1, 0],
                [0, 0.5 + w(1)], [0.5 + w(2), 0.55 + w(3)], [1, 0.5 + w(4)],
                [0, 1], [0.5 + w(5), 1], [1, 1]]
    }

    private var colors: [Color] {
        let dark = scheme == .dark
        let p = min(1, max(0, progress))
        // Top: night blue to clear blue. Middle: the icon's blue. Low centre: the agent's orange to the warp's pale blue.
        let top = dark ? Color(red: 0.04, green: 0.06, blue: 0.18).mix(with: Color(red: 0.07, green: 0.14, blue: 0.36), by: p)
                       : Color(red: 0.80, green: 0.85, blue: 0.98).mix(with: Color(red: 0.74, green: 0.84, blue: 1.0), by: p)
        let mid = dark ? Color(red: 0.10, green: 0.22, blue: 0.62).mix(with: Color(red: 0.12, green: 0.28, blue: 0.70), by: p)
                       : Color(red: 0.62, green: 0.72, blue: 0.98).mix(with: Color(red: 0.66, green: 0.78, blue: 1.0), by: p)
        let glow = dark ? Color(red: 0.78, green: 0.34, blue: 0.12).mix(with: Color(red: 0.45, green: 0.55, blue: 0.85), by: p)
                        : Color(red: 1.0, green: 0.78, blue: 0.62).mix(with: Color(red: 0.80, green: 0.85, blue: 1.0), by: p)
        let low = dark ? Color(red: 0.30, green: 0.14, blue: 0.20).mix(with: Color(red: 0.14, green: 0.22, blue: 0.48), by: p)
                       : Color(red: 0.96, green: 0.84, blue: 0.84).mix(with: Color(red: 0.86, green: 0.90, blue: 1.0), by: p)
        return [top, top, top,
                mid, mid.mix(with: glow, by: 0.35), mid,
                low, glow, low]
    }
}

/// Where you are in the welcome: the current dash is long and ink, and slides along as you go.
private struct Dashes: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == current ? Ink.ink.color : Color.primary.opacity(0.18))
                    .frame(width: i == current ? 20 : 6, height: 6)
            }
        }
        .animation(Motion.glide.animation, value: current)
        .accessibilityElement()
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

/// A step's heading: the title writes itself in, as the welcome's did; then the line on it arrives.
private struct StepHead: View {
    let title: String
    let line: String
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s8) {
            WrittenText(title, shown: shown).loomText(.title)
            Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).arrive(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, Space.s8)
        .onAppear { shown = true }
    }
}

/// A page's parts arriving in order as it comes in (`page.switch`, `delay.stagger`): each rises 8 pt and fades in
/// over 180 ms (ease-out), 20 ms after the one before, at most 6 steps. Under Reduce Motion they just fade.
private struct Arrive: ViewModifier {
    let order: Int
    @State private var here = false

    func body(content: Content) -> some View {
        content
            .opacity(here ? 1 : 0)
            .offset(y: here || Motion.reduced ? 0 : 8)
            .onAppear {
                withAnimation(.easeOut(duration: 0.18).delay(Motion.reduced ? 0 : Double(min(order, 6)) * 0.02)) { here = true }
            }
    }
}

private extension View {
    func arrive(_ order: Int) -> some View { modifier(Arrive(order: order)) }
}

// MARK: - Hello

/// The icon is where the opening's threads land, and the title writes itself in letter by letter.
private struct HelloPage: View {
    @State private var intro = Intro.shared
    @State private var shown = false
    private var landed: Bool { intro.phase == .playing }

    var body: some View {
        VStack(spacing: Space.s16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 128, height: 128)
                // After the opening the threads have landed here already: it's simply there as the window comes in.
                .scaleEffect(shown || landed || Motion.reduced ? 1 : Scale.appear)
                .opacity(shown || landed ? 1 : 0)
                .animation(Motion.bouncy.animation, value: shown)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { intro.iconFrame = $0 }
                .accessibilityHidden(true)
            WrittenText("Welcome to Loom", shown: shown)
                .font(LoomFont.title.font)
            Text("Claude Code and Codex in every folder: chats, terminals, and the changes they make, side by side.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(shown ? 1 : 0)
                .animation(Motion.quick.animation.delay(Motion.reduced ? 0 : 0.45), value: shown)
        }
        .onAppear { if intro.revealed { shown = true } }
        .onChange(of: intro.revealed) { shown = intro.revealed }  // a replay writes it in again
    }
}

/// Text that writes itself in, each letter rising out of a blur a beat after the one before (as Arc's opening does):
/// a spring per glyph, so the letters keep their kerning. Under Reduce Motion it fades in whole.
struct WrittenText: View {
    let text: String
    let shown: Bool
    init(_ text: String, shown: Bool) {
        self.text = text
        self.shown = shown
    }

    /// Each letter starts 20 ms after the last and settles on its own spring.
    static let stagger = 0.02
    static let spring = Spring(duration: 0.6, bounce: 0.26)

    var body: some View {
        if Motion.reduced {
            Text(text).opacity(shown ? 1 : 0).animation(Motion.quick.animation, value: shown)
        } else {
            let total = Double(text.count) * Self.stagger + Self.spring.settlingDuration
            Text(text)
                .textRenderer(Writing(elapsed: shown ? total : 0))
                .animation(.linear(duration: total), value: shown)
                .accessibilityLabel(text)
        }
    }

    private struct Writing: TextRenderer, Animatable {
        var elapsed: Double
        var animatableData: Double {
            get { elapsed }
            set { elapsed = newValue }
        }

        func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
            var i = 0
            for line in layout {
                for run in line {
                    for glyph in run {
                        let t = max(0, elapsed - Double(i) * WrittenText.stagger)
                        let v = WrittenText.spring.value(target: 1.0, time: t)
                        let rest = 1 - v
                        var g = ctx
                        let box = glyph.typographicBounds.rect
                        g.opacity = min(1, max(0, v))
                        g.addFilter(.blur(radius: max(0, 10 * rest)))
                        g.translateBy(x: 0, y: rest * box.height)
                        // A slight turn about the letter's foot, settling upright.
                        g.translateBy(x: box.minX, y: box.maxY)
                        g.rotate(by: .degrees(20 * rest))
                        g.translateBy(x: -box.minX, y: -box.maxY)
                        g.draw(glyph)
                        i += 1
                    }
                }
            }
        }
    }
}

// MARK: - Bring

/// Folders from other editors, each editor's newest first, a folder listed once under the first that had it.
private struct BringStep: View {
    let daemon: Daemon
    @State private var welcome = Welcome.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            StepHead(title: "Bring your projects",
                     line: "These are the folders you’ve had open in other editors. Pick the ones to open in Loom; it reads nothing else and changes nothing.")
            if let sources = welcome.sources {
                if sources.isEmpty {
                    Text("No other editors’ projects found. Open folders any time from the sidebar.").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            ForEach(Array(sources.enumerated()), id: \.element.id) { i, source in
                                group(source, source.folders).arrive(2 + i)
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                    .frame(maxHeight: 380)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: Space.s8) {
                    ProgressView().controlSize(.small)
                    Text("Looking…").foregroundStyle(.secondary)
                }
                .arrive(2)
            }
        }
        .onAppear { welcome.look(open: daemon.folders.map(\.path)) }
    }

    private func group(_ source: EditorProjects, _ folders: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let icon = source.bundleID.flatMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: icon.path)).resizable().frame(width: 16, height: 16)
                }
                Text(source.id).loomText(.headline)
            }
            .padding(.horizontal, Space.s12)
            VStack(spacing: 0) {
                ForEach(folders, id: \.self) { path in
                    let open = daemon.folders.contains { $0.path == path }
                    SettingsRow(label: (path as NSString).lastPathComponent, detail: (path as NSString).abbreviatingWithTildeInPath) {
                        if open {
                            Text("Open").foregroundStyle(.secondary)
                        } else {
                            Toggle("Open \((path as NSString).lastPathComponent) in Loom", isOn: Binding(
                                get: { welcome.picked.contains(path) },
                                set: { on in if on { welcome.picked.append(path) } else { welcome.picked.removeAll { $0 == path } } }))
                            .toggleStyle(.switch).controlSize(.small).labelsHidden()
                        }
                    }
                }
            }
            .padding(.vertical, Space.s4)
            .cardSurface()
        }
    }
}

// MARK: - Keys

/// A preset as a tile per editor; under it, the commands that preset puts on other keys, the keycaps dropping in.
private struct KeysStep: View {
    @AppStorage(Keymap.key) private var keymapName = Keymap.loom.rawValue

    var body: some View {
        let keymap = Keymap(rawValue: keymapName) ?? .loom
        VStack(alignment: .leading, spacing: Space.s12) {
            StepHead(title: "Keys you know", line: "Coming from another editor? Loom can use its keys for the commands they share. Change it any time in Settings ▸ Shortcuts.")
            HStack(spacing: Space.s8) {
                ForEach(Keymap.allCases) { k in tile(k, on: k == keymap) }
            }
            .arrive(2)
            SettingsGroup {
                ForEach([Keymap.Command.palette, .review, .search, .newAgent], id: \.self) { c in
                    let caps = keymap.keys(c).caps
                    SettingsRow(label: c.title) {
                        HStack(spacing: Space.s4) {
                            ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                                Keycap(cap).transition(.scale(scale: Scale.appear).combined(with: .opacity))
                            }
                        }
                        .id(caps)
                    }
                    .accessibilityLabel("\(c.title): \(caps.joined(separator: " "))")
                }
            }
            .animation(Motion.bouncy.animation, value: keymapName)
            .arrive(3)
        }
    }

    private func tile(_ k: Keymap, on: Bool) -> some View {
        Button { keymapName = k.rawValue } label: {
            VStack(spacing: Space.s8) {
                Group {
                    if let url = k.bundleID.flatMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
                    } else if k == .loom {
                        Image(nsImage: NSApp.applicationIconImage).resizable()
                    } else {
                        Image(systemName: "keyboard").font(.system(size: 20)).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 36, height: 36)
                Text(k.rawValue).font(.system(size: 12, weight: on ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Space.s12)
            .background(on ? Ink.paper.color.opacity(0.18) : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                    .strokeBorder(on ? Ink.ink.color : .clear, lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Keys like \(k.rawValue)")
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .animation(Motion.snap.animation, value: on)
    }
}

// MARK: - Agents

private struct AgentsStep: View {
    @State private var found: [Agent: AgentsPage.Found?] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            StepHead(title: "Your agents", line: "Loom runs the agents you already have, from your PATH, as your shell sees it. Each signs in on its own.")
            SettingsGroup(foot: "Missing one? Install it, then look again in Settings ▸ Agents. Loom never installs or signs in for you.") {
                ForEach([Agent.claude, .codex], id: \.self) { agent in
                    SettingsRow(label: agent.name, detail: detail(agent)) {
                        switch found[agent] {
                        case nil: ProgressView().controlSize(.small)
                        case .some(nil): Text("Not found").foregroundStyle(.secondary)
                        case let .some(f?):
                            HStack(spacing: Space.s4) {
                                Text(f.version).font(LoomFont.mono.font).foregroundStyle(.secondary)
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.ink.color)
                            }
                        }
                    }
                }
            }
            .arrive(2)
        }
        .task {
            await withTaskGroup(of: (Agent, AgentsPage.Found?).self) { group in
                for (agent, command) in [(Agent.claude, "claude"), (.codex, "codex")] {
                    group.addTask { (agent, await AgentsPage.find(command)) }
                }
                for await (agent, f) in group { withAnimation(Motion.quick.animation) { found[agent] = f } }
            }
        }
    }

    private func detail(_ agent: Agent) -> String {
        switch found[agent] {
        case nil: "Looking…"
        case .some(nil): "Not on your PATH"
        case let .some(f?): f.path
        }
    }
}

// MARK: - Look

private struct LookStep: View {
    @AppStorage(Appearance.key) private var theme = Appearance.auto.rawValue
    @AppStorage(AppIcon.key) private var icon = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            StepHead(title: "Make it yours", line: "Loom follows your Mac’s accent colour. Change these any time in Settings.")
            SettingsGroup {
                SettingsRow(label: "Theme") {
                    Picker("Theme", selection: $theme) {
                        ForEach(Appearance.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                }
                SettingsRow(label: "App icon") {
                    IconPicker(selection: Binding(get: { AppIcon(rawValue: icon) ?? .bundled }, set: { icon = $0.rawValue }))
                }
                .padding(.vertical, Space.s8)
            }
            .arrive(2)
        }
        .onChange(of: theme) { Appearance.apply() }
        .onChange(of: icon) { AppIcon.apply() }
    }
}

// MARK: - Start

private struct StartStep: View {
    let daemon: Daemon

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s12) {
            StepHead(title: "Pick a folder", line: "Agents work in folders. Open one to start; add more from the sidebar whenever you like.")
            if daemon.folders.isEmpty {
                Button("Open Folder…") { Workspace.shared.openFolder() }.buttonStyle(ProminentButtonStyle()).arrive(2)
            } else {
                SettingsGroup(title: "Open in Loom") {
                    ForEach(daemon.folders.prefix(4)) { f in
                        SettingsRow(label: f.name, detail: (f.path as NSString).abbreviatingWithTildeInPath) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.ink.color)
                        }
                    }
                }
                .arrive(2)
                Button("Open Another Folder…") { Workspace.shared.openFolder() }.buttonStyle(QuietCapsuleButtonStyle()).arrive(3)
            }
        }
    }
}
