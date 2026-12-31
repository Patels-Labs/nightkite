// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import SwiftUI
import ScreenCaptureKit

/// `Nightkite --snapshot out.png [--snapshot-after 3] [--snapshot-appearance light|dark] [--snapshot-frames N --snapshot-every ms]`: once the window has settled, writes it (glass, Metal and all)
/// to a PNG and quits. Captures only this app's own windows, so it needs no Screen Recording permission.
/// For checking the UI against the design from a script or a reviewer with no screen access.
enum Snapshot {
    static var path: String? { argument("--snapshot") }
    /// `--snapshot-settings General|Agents|Relay|Shortcuts|About[/Acknowledgements|/Made for Nightkite]`: snapshot Settings instead.
    static var settings: String? { argument("--snapshot-settings") }
    /// `--snapshot-palette <query>`: with the command palette open on that query.
    static var palette: String? { argument("--snapshot-palette") }
    /// `--snapshot-relay`: the sidebar's Relay popover, open (and captured instead of the window).
    static var relay: Bool { CommandLine.arguments.contains("--snapshot-relay") || popover != nil }
    /// `--snapshot-popover model|mode|context`: the open chat's popover, open (and captured instead of the window).
    static var popover: String? { argument("--snapshot-popover") }
    /// `--snapshot-welcome hello|bring|keys|agents|look|start`: with the welcome open on that step.
    static var welcome: String? { argument("--snapshot-welcome") }
    /// `--snapshot-opening` (with `NIGHTKITE_INTRO=1`): the Mac's opening, all of this app's windows on the screen, from its
    /// start to its end; each frame is named for its moment (out-1.234.png). Half size, as fast as it can.
    static var opening: Bool { CommandLine.arguments.contains("--snapshot-opening") }
    /// (`--snapshot-draft <text>`: see `runIfRequested`.)
    /// `--snapshot-lab`: a window of NightKit's selector and switches on throwaway state (nothing is saved), captured
    /// instead of the main one.
    static var lab: Bool { CommandLine.arguments.contains("--snapshot-lab") }
    /// `--snapshot-drag x1,y1,x2,y2[,ms]`: as the frames start, presses at x1,y1 in the captured window (points from
    /// its content's top left), holds a beat, drags to x2,y2 over ms (600), and lets go. Same point twice: a click (70 ms down).
    /// `--snapshot-scroll x,y,dy,ms`: ms after the frames start, a trackpad's scroll of dy points (up is positive) at x,y.
    /// `--snapshot-smooth <points a second>`: scrolls the longest list for 3 s first, and says how long each frame took. 0: chooses the next
    /// commit each frame instead, faster than a held arrow.
    /// `--snapshot-active`: in front for the capture, so its buttons and lights have their colours. Takes focus briefly.
    /// `--snapshot-ax`: also writes what VoiceOver is given, as an indented list, beside the picture (out.ax.txt).
    /// `--snapshot-search`: with Search open; as the frames start its selector moves from All to Active (for motion).
    static var search: Bool { CommandLine.arguments.contains("--snapshot-search") }
    /// `--snapshot-history`: with the folder's commits open. It takes no value, so put it last: a word after it that isn't
    /// a flag's is a file to open, to AppKit, and the main window never comes.
    /// `--snapshot-history-to row[,file]`: as the frames start, that commit is chosen (for motion), then that file of it opens.
    static var history: Bool { CommandLine.arguments.contains("--snapshot-history") }
    /// `--snapshot-pulls`: with the folder's pull requests open (put it last, too).
    static var pulls: Bool { CommandLine.arguments.contains("--snapshot-pulls") }
    /// `--snapshot-hover-link`: Markdown links' hit areas are tinted, to check that they sit over the links.
    static var hoverLink: Bool { CommandLine.arguments.contains("--snapshot-hover-link") }
    /// `--snapshot-settings-to <page>`: with `--snapshot-settings`, moves Settings to that page as the frames start.

    @MainActor static func runIfRequested() {
        guard let path else { return }
        let delay = Double(argument("--snapshot-after") ?? "") ?? 3
        if let look = argument("--snapshot-appearance") { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        if lab {
            let w = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 360, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
            w.identifier = NSUserInterfaceItemIdentifier("snapshot-lab")
            w.contentView = FirstClick(rootView: Lab())
            w.makeKeyAndOrderFront(nil)
            labWindow = w
        }
        if opening {
            Task { @MainActor in
                do { try await recordOpening(path) } catch { FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8)); exit(1) }
                exit(0)
            }
            return
        }
        Task { @MainActor in
            if search { Workspace.shared.open(Workspace.search) }
            // `--snapshot-pull number[,part[,file]]`: with that pull request open, on part 0 to 2, at a file by its place.
            let pull = argument("--snapshot-pull")?.split(separator: ",").compactMap { Int($0) } ?? []
            if let number = pull.first {
                try? await Task.sleep(for: .seconds(max(0, delay - 5)))
                if let folder = Workspace.shared.folder {
                    let key = Daemon.PullKey(folder: folder, number: number)
                    Workspace.shared.openPull(key)
                    try? await Task.sleep(for: .seconds(4))
                    if pull.count > 1 {
                        Workspace.shared.pullViews[Workspace.pull(key)] = .init(part: Workspace.PullView.Part.allCases[pull[1]], file: pull.count > 2 ? Daemon.shared.pullDetails[key]?.value?.files?.files[pull[2]].path : nil)
                    }
                }
            }
            // `--snapshot-draft <text>`: the open chat's reply box holds this (for its `/` and `@` lists).
            if let draft = argument("--snapshot-draft") {
                try? await Task.sleep(for: .seconds(max(0, delay - 1.5)))
                if let id = Workspace.shared.selected { Workspace.shared.drafts[id] = draft }
                try? await Task.sleep(for: .seconds(1.5))
            } else {
                try? await Task.sleep(for: .seconds(delay))
            }
            do {
                let content = try await SCShareableContent.currentProcess
                guard let window = target,
                      let sc = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) })
                else { throw CocoaError(.fileNoSuchFile) }
                if CommandLine.arguments.contains("--snapshot-active") {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                    try await Task.sleep(for: .milliseconds(500))
                }
                if CommandLine.arguments.contains("--snapshot-ax") {
                    try axTree().write(toFile: (path as NSString).deletingPathExtension + ".ax.txt", atomically: true, encoding: .utf8)
                }
                let config = SCStreamConfiguration()
                config.width = Int(sc.frame.width * window.backingScaleFactor)
                config.height = Int(sc.frame.height * window.backingScaleFactor)
                config.ignoreShadowsSingleWindow = true
                config.showsCursor = false
                var filter = SCContentFilter(desktopIndependentWindow: sc)
                // A chat popover: the main window with every window of this app over it, cropped to the main one.
                if popover != nil, let main = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
                   let mainSC = content.windows.first(where: { $0.windowID == CGWindowID(main.windowNumber) }),
                   let display = content.displays.first(where: { $0.frame.intersects(mainSC.frame) }) {
                    filter = SCContentFilter(display: display, including: content.windows.filter { $0.isOnScreen })
                    config.sourceRect = mainSC.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                    config.width = Int(mainSC.frame.width * main.backingScaleFactor)
                    config.height = Int(mainSC.frame.height * main.backingScaleFactor)
                }
                // `--snapshot-frames N [--snapshot-every ms]`: N frames, out-001.png…, for studying motion.
                let frames = Int(argument("--snapshot-frames") ?? "") ?? 1
                let every = Double(argument("--snapshot-every") ?? "") ?? 100
                if search { Workspace.shared.searchArchived = false }
                if let to = argument("--snapshot-history-to")?.split(separator: ",").compactMap({ Int($0) }), let row = to.first, let g = Daemon.shared.log?.graph, g.commits.indices.contains(row) {
                    Workspace.shared.commit = g.commits[row].hash
                    if to.count > 1 {
                        try? await Task.sleep(for: .milliseconds(800))
                        Workspace.shared.commitFile = Daemon.shared.commit?.files.dropFirst(to[1]).first
                    }
                }
                if let to = argument("--snapshot-settings-to") { Workspace.shared.settingsPage = to }
                if let d = argument("--snapshot-drag")?.split(separator: ",").compactMap({ Double($0) }), d.count >= 4 { drag(d, in: window) }
                if let d = argument("--snapshot-scroll")?.split(separator: ",").compactMap({ Double($0) }), d.count == 4 { scroll(d, in: window) }
                if let v = argument("--snapshot-smooth").flatMap(Double.init) { await Smooth.run(v, in: window) }
                for i in 1...max(1, frames) {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    let out = frames > 1 ? (path as NSString).deletingPathExtension + String(format: "-%03d.png", i) : path
                    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    if i < frames { try await Task.sleep(for: .milliseconds(Int(every))) }
                }
                print("snapshot: \(path)")
                exit(0)
            } catch {
                // Without capture rights, draw the view tree instead: layout and text, but no glass or Metal.
                if let view = target?.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil {
                        print("snapshot (drawn, no glass): \(path)")
                        exit(0)
                    }
                }
                FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
                try? "\(error)".write(toFile: path + ".err", atomically: true, encoding: .utf8)
                exit(1)
            }
        }
    }

    @MainActor private static func recordOpening(_ path: String) async throws {
        let began = Date()
        var frames = 0
        while Intro.shared.phase != .done {
            if frames == 0, Date().timeIntervalSince(began) > 10 { break }
            let t = Intro.shared.time
            guard t > 0 else { try await Task.sleep(for: .milliseconds(20)); continue }
            let content = try await SCShareableContent.currentProcess
            guard let screen = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true })?.screen,
                  let display = content.displays.first(where: { $0.frame.size == screen.frame.size }) else { throw CocoaError(.fileNoSuchFile) }
            let config = SCStreamConfiguration()
            config.width = display.width
            config.height = display.height
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: content.windows.filter(\.isOnScreen)), configuration: config)
            let out = (path as NSString).deletingPathExtension + String(format: "-%05.3f.png", t)
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            frames += 1
        }
        guard frames > 0 else { throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the opening didn't play (NIGHTKITE_INTRO=1?)"]) }
        print("snapshot: \(path)")
    }

    @MainActor private static var labWindow: NSWindow?

    /// Real mouse events, sent to the window: down, a held beat, drags along the line, up.
    @MainActor private static func drag(_ d: [Double], in w: NSWindow) {
        let ms = d.count > 4 ? d[4] : 600
        // Straight to the view under the press (as the window would, minus its first-click rule), so it works while
        // another app is in front and never takes focus.
        let h = w.contentView?.bounds.height ?? 0
        let root = w.contentView?.superview ?? w.contentView
        let view = root?.hitTest(NSPoint(x: d[0], y: h - d[1]))
        func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double) {
            guard let view, let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: h - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: view.mouseDown(with: e)
            case .leftMouseDragged: view.mouseDragged(with: e)
            default: view.mouseUp(with: e)
            }
        }
        Task { @MainActor in
            send(.leftMouseDown, d[0], d[1])
            let click = d[0] == d[2] && d[1] == d[3]
            try? await Task.sleep(for: .milliseconds(click ? 70 : 150))  // a click is as quick as a real one
            if !click {
                let steps = max(1, Int(ms / 16))
                for i in 1...steps {
                    let t = Double(i) / Double(steps)
                    send(.leftMouseDragged, d[0] + (d[2] - d[0]) * t, d[1] + (d[3] - d[1]) * t)
                    try? await Task.sleep(for: .milliseconds(16))
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            send(.leftMouseUp, d[2], d[3])
        }
    }

    /// What VoiceOver gets from this app: each thing's role, name, value and the actions it takes. Asked for through the
    /// accessibility API (an app may ask about itself), which is also what makes SwiftUI build its tree.
    @MainActor private static func axTree() -> String {
        var out = ""
        func get(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 60, get(e, kAXHiddenAttribute) as? Bool != true else { return }
            let role = get(e, kAXRoleAttribute) as? String ?? "?"
            var actions: CFArray?
            AXUIElementCopyActionNames(e, &actions)
            let own = (actions as? [String] ?? []).filter { $0 != "AXScrollToVisible" && $0 != "AXShowMenu" }
                .map { $0.hasPrefix("Name:") ? String($0.dropFirst(5).prefix { $0 != "\n" }) : $0 }
            let words = [get(e, kAXDescriptionAttribute) as? String, get(e, kAXTitleAttribute) as? String, (get(e, kAXValueAttribute) as? String).map { "= \($0)" },
                         (get(e, kAXPlaceholderValueAttribute) as? String).map { "“\($0)”" }, (get(e, kAXHelpAttribute) as? String).map { "(\($0))" }, get(e, kAXSelectedAttribute) as? Bool == true ? "[selected]" : nil, get(e, kAXEnabledAttribute) as? Bool == false ? "[disabled]" : nil,
                         own.isEmpty ? nil : "{\(own.joined(separator: ", "))}"].compactMap { $0 }.filter { !$0.isEmpty && $0 != "= " && $0 != "()" }
            if !words.isEmpty || role == "AXButton" || role == "AXImage" {
                out += String(repeating: " ", count: depth) + role + " " + words.joined(separator: " ").replacingOccurrences(of: "\n", with: " ⏎ ") + "\n"
            }
            // A text area (the terminal): what VoiceOver's line keys read, and where it puts the cursor.
            if role == "AXTextArea" {
                func ask(_ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
                    var v: CFTypeRef?
                    return AXUIElementCopyParameterizedAttributeValue(e, name as CFString, arg, &v) == .success ? v : nil
                }
                let lines = (0..<40).compactMap { ask(kAXRangeForLineParameterizedAttribute, $0 as CFNumber).flatMap { ask(kAXStringForRangeParameterizedAttribute, $0) as? String } }
                out += String(repeating: " ", count: depth + 1) + "cursor on line \(get(e, kAXInsertionPointLineNumberAttribute) as? Int ?? -1), lines \(lines)\n"
            }
            for c in get(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] where get(c, kAXRoleAttribute) as? String != "AXMenuBar" { walk(c, depth + 1) }
        }
        walk(AXUIElementCreateApplication(getpid()), 0)
        return out
    }

    /// A trackpad's scroll, sent to the view under the point: began, 20 moves, ended.
    @MainActor private static func scroll(_ d: [Double], in w: NSWindow) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(d[3]))
            let root = w.contentView?.superview ?? w.contentView
            let view = root?.hitTest(NSPoint(x: d[0], y: (w.contentView?.bounds.height ?? 0) - d[1]))
            for i in 0...21 {
                let phase: Int64 = i == 0 ? 1 : i == 21 ? 4 : 2
                guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: phase == 2 ? Int32(d[2] / 20) : 0, wheel2: 0, wheel3: 0) else { return }
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                if let n = NSEvent(cgEvent: e) { view?.scrollWheel(with: n) }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Scrolls the window's longest list a frame at a time and times the main thread's work for each, which is what
    /// drops frames: a 120 Hz screen leaves it 8.3 ms, a 60 Hz one 16.7.
    @MainActor private final class Smooth: NSObject {
        private let scroll: NSScrollView, speed: Double
        private var down = true, last = 0.0, due = 0.0, began = 0.0, missed = 0, work: [Double] = [], done: CheckedContinuation<Void, Never>?

        private init(_ scroll: NSScrollView, _ speed: Double) { (self.scroll, self.speed) = (scroll, speed) }

        static func run(_ speed: Double, in w: NSWindow) async {
            func all(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(all) }
            guard let list = w.contentView.map(all)?.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return print("smooth: nothing scrolls") }
            let s = Smooth(list, speed)
            let link = w.contentView!.displayLink(target: s, selector: #selector(tick))
            await withCheckedContinuation { s.done = $0; link.add(to: .main, forMode: .common) }
            link.invalidate()
            let slow = s.work.enumerated().sorted { $0.element > $1.element }.prefix(3).map { "#\($0.offset) \(Int($0.element))" }.joined(separator: ", ")
            let t = s.work.sorted(), at = { (q: Double) in String(format: "%.1f", t[min(t.count - 1, Int(Double(t.count) * q))]) }
            print("smooth: \(Int(speed)) pt/s over \(Int(list.documentView?.frame.height ?? 0)) pt, \(t.count) frames, \(s.missed) missed; ms of work: half \(at(0.5)), 95% \(at(0.95)), 99% \(at(0.99)), worst \(slow); over 8.3: \(t.count { $0 > 8.3 }), over 16.7: \(t.count { $0 > 16.7 })")
        }

        @objc private func tick(_ link: CADisplayLink) {
            let now = link.timestamp, clip = scroll.contentView
            if began == 0 { (began, last) = (now, now); return }
            if now - last > link.duration * 1.5 { missed += Int(((now - last) / link.duration).rounded()) - 1 }
            let step = speed * link.duration, end = (scroll.documentView?.frame.height ?? 0) - clip.bounds.height
            last = now
            let start = CACurrentMediaTime()
            if speed == 0, let g = Daemon.shared.log?.graph, let i = Workspace.shared.commit.flatMap(g.row), i + 1 < g.commits.count { Workspace.shared.commit = g.commits[i + 1].hash }
            var y = clip.bounds.origin.y + (down ? step : -step)
            if y > end || y < 0 { down.toggle(); y = min(max(y, 0), end) }
            if speed > 0 {
                clip.scroll(to: NSPoint(x: 0, y: (y * 2).rounded() / 2))  // on a pixel, as a trackpad's is
                scroll.reflectScrolledClipView(clip)
            }
            scroll.window?.layoutIfNeeded()
            CATransaction.flush()
            work.append((CACurrentMediaTime() - start) * 1000)
            if now - began > 3 { done?.resume(); done = nil }
        }
    }

    /// Takes the first click even while another app is in front, so a recording never needs to take focus.
    private final class FirstClick<V: View>: NSHostingView<V> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// The selector and switches on state of their own, for recording their motion.
    private struct Lab: View {
        @State private var choice = "all"
        @State private var a = false
        @State private var b = true
        var body: some View {
            VStack(alignment: .leading, spacing: Space.s24) {
                ChoiceTrack("Lab", options: [.init(id: "all", name: "All"), .init(id: "active", name: "Active"), .init(id: "archived", name: "Archived")],
                            chosen: choice) { id in Task { try? await Task.sleep(for: .milliseconds(60)); choice = id } }  // lands a beat later, as a saved setting or the agent's answer does
                HStack(spacing: Space.s24) {
                    NightSwitch("A", isOn: Binding(get: { a }, set: { on in Task { try? await Task.sleep(for: .milliseconds(60)); a = on } }))
                    NightSwitch("B", isOn: $b)
                }
            }
            .padding(Space.s24)
            .frame(width: 360, height: 160, alignment: .topLeading)
        }
    }

    /// The window to capture: the lab, the main one, or Settings.
    @MainActor private static var target: NSWindow? {
        if lab { return labWindow }
        if relay { return NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") } }
        return NSApp.windows.first { $0.isVisible && (settings == nil ? $0.canBecomeMain : $0.identifier?.rawValue.contains("settings") == true) }
    }

    private static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
