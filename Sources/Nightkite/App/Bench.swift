// SPDX-License-Identifier: Apache-2.0
import AppKit
import QuartzCore
import Shuttle

/// `Nightkite --bench-latency`: types into `/bin/cat` through the real keyDown path and times each keystroke to the
/// present of the frame that shows it (`MTLDrawable.presentedTime`). Prints JSON and exits.
@MainActor
enum Bench {
    nonisolated static let latencyRequested = CommandLine.arguments.contains("--bench-latency")
    private static var activity: NSObjectProtocol?

    static func latency(_ view: TerminalView) {
        guard view.id != nil, let window = view.window else { finish(["ok": false, "error": "no terminal"]) }
        NSApp.activate()  // a hidden window's presents are throttled, which would time the throttling
        window.makeKeyAndOrderFront(nil)
        // Activation is cooperative (macOS 14+): with another app in front this one stays in the background, where
        // App Nap coalesces its timers. Opt out for the run, so the bench times Nightkite, not the nap.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Timing keystroke latency")
        let run = Latency(view: view, window: window)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run.next() }  // cat and first frames settle
    }

    @MainActor
    private final class Latency {
        let view: TerminalView
        let key: NSEvent
        var times: [Double] = []
        var arrivals: [Double] = []
        var dropped = 0  // keystroke → screen frame applied, before the GPU

        init(view: TerminalView, window: NSWindow) {
            self.view = view
            key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "x",
                                   charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
        }

        func next() {
            guard times.count + dropped < 200 else { return report(times, arrivals, dropped) }
            let sent = CACurrentMediaTime()
            view.onPresent = { presented in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if presented > 0 {  // 0: the drawable was never shown, so there's nothing to time
                            self.times.append((presented - sent) * 1000)
                            self.arrivals.append((self.view.lastFrameAt - sent) * 1000)
                        } else { self.dropped += 1 }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.next() }  // each key lands alone
                    }
                }
            }
            view.keyDown(with: key)
        }
    }

    private static func report(_ ms: [Double], _ frame: [Double], _ dropped: Int) {
        guard !ms.isEmpty else { finish(["ok": false, "error": "no frame was presented", "dropped": dropped]) }
        func pct(_ v: [Double], _ q: Double) -> Double { let s = v.sorted(); return (s[min(s.count - 1, Int(Double(s.count) * q))] * 100).rounded() / 100 }
        let p50 = pct(ms, 0.5), p99 = pct(ms, 0.99)
        // §3 target: p50 ≤ 6 ms, p99 ≤ 12 ms, keystroke to present. `frame…` is keystroke to the screen frame applied:
        // Nightkite's own part (≈0.25 ms p50). The rest is the window server presenting it, a refresh or two, so p99 needs
        // the window in front on a 120 Hz display; behind other apps it is presented later.
        finish(["ok": p50 <= 6 && p99 <= 12 && dropped == 0, "samples": ms.count, "p50ms": p50, "p99ms": p99, "maxms": pct(ms, 1),
                "frameP50ms": pct(frame, 0.5), "frameP99ms": pct(frame, 0.99), "dropped": dropped])
    }

    private static func finish(_ result: [String: Any]) -> Never {
        // The bench ran its own daemon on a temp socket; leave nothing behind.
        if let pid = Daemon.shared.daemonPID { DaemonLauncher.stop(pid: pid) }
        try? FileManager.default.removeItem(atPath: (Daemon.socket as NSString).deletingLastPathComponent)
        let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(result["ok"] as? Bool == true ? 0 : 1)
    }
}
