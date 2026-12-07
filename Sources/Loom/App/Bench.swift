import AppKit
import QuartzCore

/// `Loom --bench-latency`: types into `/bin/cat` through the real keyDown path and times each keystroke to the
/// present of the frame that shows it (`MTLDrawable.presentedTime`). Prints JSON and exits.
@MainActor
enum Bench {
    static let latencyRequested = CommandLine.arguments.contains("--bench-latency")

    static func latency(_ view: TerminalView) {
        guard view.id != nil, let window = view.window else { finish(["ok": false, "error": "no terminal"]) }
        NSApp.activate()  // a hidden window's presents are throttled, which would time the throttling
        window.makeKeyAndOrderFront(nil)
        let run = Latency(view: view, window: window)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run.next() }  // cat and first frames settle
    }

    @MainActor
    private final class Latency {
        let view: TerminalView
        let key: NSEvent
        var times: [Double] = []
        var arrivals: [Double] = []  // keystroke → screen frame applied, before the GPU

        init(view: TerminalView, window: NSWindow) {
            self.view = view
            key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "x",
                                   charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
        }

        func next() {
            guard times.count < 200 else { return report(times, arrivals) }
            let sent = CACurrentMediaTime()
            view.onPresent = { presented in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.times.append((presented - sent) * 1000)
                        self.arrivals.append((self.view.lastFrameAt - sent) * 1000)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { self.next() }  // each key lands alone
                    }
                }
            }
            view.keyDown(with: key)
        }
    }

    private static func report(_ ms: [Double], _ frame: [Double]) {
        func pct(_ v: [Double], _ q: Double) -> Double { let s = v.sorted(); return (s[min(s.count - 1, Int(Double(s.count) * q))] * 100).rounded() / 100 }
        let p50 = pct(ms, 0.5), p99 = pct(ms, 0.99)
        // §3 target: p50 ≤ 6 ms, p99 ≤ 12 ms.
        finish(["ok": p50 <= 6 && p99 <= 12, "samples": ms.count, "p50ms": p50, "p99ms": p99, "maxms": pct(ms, 1),
                "frameP50ms": pct(frame, 0.5), "frameP99ms": pct(frame, 0.99)])
    }

    private static func finish(_ result: [String: Any]) -> Never {
        let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(result["ok"] as? Bool == true ? 0 : 1)
    }
}
