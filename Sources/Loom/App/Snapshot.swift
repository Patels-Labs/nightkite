import AppKit
import ScreenCaptureKit

/// `Loom --snapshot out.png [--snapshot-after 3] [--snapshot-appearance light|dark] [--snapshot-frames N --snapshot-every ms]`: once the window has settled, writes it (glass, Metal and all)
/// to a PNG and quits. Captures only this app's own windows, so it needs no Screen Recording permission.
/// For checking the UI against the design from a script or a reviewer with no screen access.
enum Snapshot {
    static var path: String? { argument("--snapshot") }
    /// `--snapshot-settings General|Agents|Relay|Shortcuts|About[/Acknowledgements|/Made for Loom]`: snapshot Settings instead.
    static var settings: String? { argument("--snapshot-settings") }
    /// `--snapshot-palette <query>`: with the command palette open on that query.
    static var palette: String? { argument("--snapshot-palette") }
    /// `--snapshot-relay`: the sidebar's Relay popover, open (and captured instead of the window).
    static var relay: Bool { CommandLine.arguments.contains("--snapshot-relay") || popover != nil }
    /// `--snapshot-popover model|mode|context`: the open chat's popover, open (and captured instead of the window).
    static var popover: String? { argument("--snapshot-popover") }
    /// `--snapshot-welcome hello|bring|keys|agents|look|start`: with the welcome open on that step.
    static var welcome: String? { argument("--snapshot-welcome") }
    /// `--snapshot-search`: with Search open; as the frames start its selector moves from All to Active (for motion).
    /// (`--snapshot-draft <text>`: see `runIfRequested`.)
    static var search: Bool { CommandLine.arguments.contains("--snapshot-search") }

    @MainActor static func runIfRequested() {
        guard let path else { return }
        let delay = Double(argument("--snapshot-after") ?? "") ?? 3
        if let look = argument("--snapshot-appearance") { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        Task { @MainActor in
            if search { Workspace.shared.open(Workspace.search) }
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
                let config = SCStreamConfiguration()
                config.width = Int(sc.frame.width * window.backingScaleFactor)
                config.height = Int(sc.frame.height * window.backingScaleFactor)
                config.ignoreShadowsSingleWindow = true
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

    /// The window to capture: the main one, or Settings.
    @MainActor private static var target: NSWindow? {
        if relay { return NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") } }
        return NSApp.windows.first { $0.isVisible && (settings == nil ? $0.canBecomeMain : $0.identifier?.rawValue.contains("settings") == true) }
    }

    private static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
