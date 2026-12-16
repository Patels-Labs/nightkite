import AppKit
import ScreenCaptureKit

/// `Loom --snapshot out.png [--snapshot-after 3] [--snapshot-appearance light|dark]`: once the window has settled, writes it (glass, Metal and all)
/// to a PNG and quits. Captures only this app's own windows, so it needs no Screen Recording permission.
/// For checking the UI against the design from a script or a reviewer with no screen access.
enum Snapshot {
    static var path: String? { argument("--snapshot") }
    /// `--snapshot-settings General|Agents|Relay|Shortcuts|About[/Acknowledgements|/Made for Loom]`: snapshot Settings instead.
    static var settings: String? { argument("--snapshot-settings") }
    /// `--snapshot-palette <query>`: with the command palette open on that query.
    static var palette: String? { argument("--snapshot-palette") }
    /// `--snapshot-welcome hello|bring|keys|agents|look|start`: with the welcome open on that step.
    static var welcome: String? { argument("--snapshot-welcome") }

    @MainActor static func runIfRequested() {
        guard let path else { return }
        let delay = Double(argument("--snapshot-after") ?? "") ?? 3
        if let look = argument("--snapshot-appearance") { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            do {
                let content = try await SCShareableContent.currentProcess
                guard let window = target,
                      let sc = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) })
                else { throw CocoaError(.fileNoSuchFile) }
                let config = SCStreamConfiguration()
                config.width = Int(sc.frame.width * window.backingScaleFactor)
                config.height = Int(sc.frame.height * window.backingScaleFactor)
                config.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
                let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                try png?.write(to: URL(fileURLWithPath: path))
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
        NSApp.windows.first { $0.isVisible && (settings == nil ? $0.canBecomeMain : $0.identifier?.rawValue.contains("settings") == true) }
    }

    private static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
