// SPDX-License-Identifier: Apache-2.0
import AppKit
import ScreenCaptureKit
// rec <out.mov> <stop file>: records the main display and its sound until the file appears; prints "recording <epoch>"
// once capturing. Every app with a window when it starts, shown or not, is left out, sound too, but for what draws the
// desktop and the Dock: so it's the wallpaper and whatever opens next.
let out = URL(fileURLWithPath: CommandLine.arguments[1]); let stop = CommandLine.arguments[2]
final class D: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {}
let d = D()
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let display = content.displays.first { $0.displayID == CGMainDisplayID() }!
        guard display.width == 1680, display.height == 1050 else { print("error: the main display must be 1680 x 1050 points, not \(display.width) x \(display.height)"); exit(1) }
        let desktop = ["com.apple.dock", "com.apple.wallpaper.agent", "com.apple.WindowManager"]
        let others = content.applications.filter { !desktop.contains($0.bundleIdentifier) && $0.processID != getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: others, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = display.width * 2; cfg.height = display.height * 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.capturesAudio = true; cfg.sampleRate = 48000; cfg.channelCount = 2
        cfg.showsCursor = false
        let stream = SCStream(filter: filter, configuration: cfg, delegate: d)
        let rc = SCRecordingOutputConfiguration(); rc.outputURL = out; rc.outputFileType = .mov
        try stream.addRecordingOutput(SCRecordingOutput(configuration: rc, delegate: d))
        try await stream.startCapture()
        print("recording \(Date().timeIntervalSince1970)"); fflush(stdout)
        while !FileManager.default.fileExists(atPath: stop) { try await Task.sleep(for: .milliseconds(100)) }
        try await stream.stopCapture()
        try await Task.sleep(for: .seconds(1))
        print("done"); exit(0)
    } catch { print("error: \(error)"); exit(1) }
}
RunLoop.main.run()
