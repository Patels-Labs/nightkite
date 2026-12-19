// SPDX-License-Identifier: Apache-2.0
import AppKit
import ApplicationServices
// drive <rec.log> <cursor.log> <app's program> <home> <bundle id>: waits for the recorder, launches the demo copy, walks
// the welcome with a real cursor on eased paths, logging "t x y kind" (t from the recording's start, points, top-left
// origin) and "step:<name>" as each page comes. Each click first checks that
// the mouse is where it left it and the demo copy is in front, and stops if not.
let a = CommandLine.arguments
let logURL = URL(fileURLWithPath: a[2]), bundleID = a[5]
var start = 0.0
while true {
    if let s = try? String(contentsOfFile: a[1], encoding: .utf8), let l = s.split(separator: "\n").first(where: { $0.hasPrefix("recording ") }) {
        start = Double(l.split(separator: " ")[1])!; break
    }
    usleep(20_000)
}
func stop(_ why: String) -> Never { print(why); exit(1) }
var lines: [String] = []
func now() -> Double { Date().timeIntervalSince1970 - start }
func log(_ p: CGPoint, _ k: String) { lines.append(String(format: "%.4f %.1f %.1f %@", now(), p.x, p.y, k)) }
func wait(_ s: Double) { usleep(useconds_t(s * 1_000_000)) }
var pos = CGPoint(x: 1500, y: 1000)
func post(_ t: CGEventType, _ p: CGPoint) { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
func move(to b: CGPoint, _ d: Double) {
    let a = pos, n = Int(d * 120), dist = hypot(b.x - a.x, b.y - a.y)
    let nx = -(b.y - a.y) / max(dist, 1), ny = (b.x - a.x) / max(dist, 1)
    for i in 1...max(n, 1) {
        let t = Double(i) / Double(max(n, 1))
        let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        let arc = sin(.pi * e) * dist * 0.06
        let p = CGPoint(x: a.x + (b.x - a.x) * e + nx * arc, y: a.y + (b.y - a.y) * e + ny * arc)
        post(.mouseMoved, p); log(p, "m"); wait(1.0 / 120)
    }
    pos = b
}
func click() {
    if let at = CGEvent(source: nil)?.location, hypot(at.x - pos.x, at.y - pos.y) > 4 { stop("the mouse was moved by hand") }
    if attr(app, kAXFrontmostAttribute) as? Bool != true { stop("another app came to the front") }  // never click in it
    for (t, k) in [(CGEventType.leftMouseDown, "down"), (.leftMouseUp, "up")] {
        let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: pos, mouseButton: .left)!
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.post(tap: .cghidEventTap); log(pos, k)
        if t == .leftMouseDown { wait(0.09) }
    }
}

var app: AXUIElement!
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, n as CFString, &v); return v }
var element: AXUIElement?
func window(_ dialog: Bool) -> AXUIElement? {
    ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).first { (attr($0, kAXSubroleAttribute) as? String == "AXDialog") == dialog }
}
/// `role` nil: anything showing the name, its text too.
func find(_ name: String, role: String? = "AXButton", dialog: Bool = false) -> CGRect? {
    guard let w = window(dialog) else { return nil }
    var found: CGRect?
    func walk(_ e: AXUIElement) {
        if found != nil { return }
        let r = attr(e, kAXRoleAttribute) as? String ?? ""
        let t = ([kAXTitleAttribute, kAXDescriptionAttribute] + (role == nil ? [kAXValueAttribute] : [])).compactMap { attr(e, $0) as? String }.first { !$0.isEmpty } ?? ""
        if role == nil || r == role, t.hasPrefix(name) {
            var p = CGPoint.zero, s = CGSize.zero
            if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
            if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
            if s.width > 0 { found = CGRect(origin: p, size: s); element = e; return }
        }
        for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c) }
    }
    walk(w); return found
}
func await_(_ name: String, role: String? = "AXButton", dialog: Bool = false) -> CGRect {
    for _ in 0..<200 { if let r = find(name, role: role, dialog: dialog) { return r }; wait(0.05) }
    stop("couldn't find \(name)")
}
func centre(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
func go(_ name: String, _ d: Double = 1.0) { move(to: centre(await_(name)), d); wait(0.22); click() }
func mark(_ s: String) { log(pos, "step:" + s) }

/// This app's windows over 500 pt wide that are on screen: the opening draws in two more over the main one.
func wide(_ pid: pid_t) -> Int {
    ((CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []).count {
        $0[kCGWindowOwnerPID as String] as? pid_t == pid && (($0[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) > 500
    }
}

// The demo copy's own settings, from nothing: where its window sits, and the Open panel on the stand-in projects.
let settings = UserDefaults(suiteName: bundleID)!
settings.removePersistentDomain(forName: bundleID)
settings.set("120 60 1440 900 0 0 1680 1020 ", forKey: "NSWindow Frame main")
settings.set(try! URL(fileURLWithPath: a[4] + "/Projects").bookmarkData(), forKey: "NSOSPLastRootDirectory")
settings.set("{880, 448}", forKey: "NSNavPanelExpandedSizeForOpenMode")
settings.set(1, forKey: "NSNavPanelFileLastListModeForOpenModeKey")
settings.synchronize()

CGWarpMouseCursorPosition(pos); log(pos, "m")
wait(1.0)
let p = Process(); p.executableURL = URL(fileURLWithPath: a[3])
p.environment = ProcessInfo.processInfo.environment.merging(["NIGHTKITE_HOME": a[4], "NIGHTKITE_INTRO": "1"]) { $1 }
try! p.run(); mark("launch")
app = AXUIElementCreateApplication(p.processIdentifier)
for _ in 0..<200 { if let r = NSRunningApplication(processIdentifier: p.processIdentifier), r.isFinishedLaunching { r.activate(); break }; wait(0.02) }
AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
// The opening is on while its two full-screen windows are up, and has played right through if that's about 6.4 s.
for _ in 0..<400 where wide(p.processIdentifier) < 3 { wait(0.01) }
let opened = now(); mark("opening")
for _ in 0..<1000 where wide(p.processIdentifier) > 1 { wait(0.01) }
mark("hello")
if now() - opened < 6 { stop("the opening was cut short (\(now() - opened) s): something took the focus") }
_ = await_("Get Started"); wait(2.4)
go("Get Started", 1.3); mark("bring"); wait(1.8)
let row = await_("Nightkite,", role: "AXCheckBox")
move(to: CGPoint(x: row.maxX - 30, y: row.midY), 1.0); wait(0.3); click(); wait(1.1)
go("Continue", 0.9); mark("keys"); wait(1.6)
go("Keys like VS Code", 0.9); wait(1.4)
go("Continue", 0.9); mark("agents"); wait(1.2)
for _ in 0..<160 where find("Looking", role: nil) != nil { wait(0.05) }  // until the agents are found
wait(1.6)
go("Continue", 0.8); mark("look"); wait(2.2)
go("Continue", 0.8); mark("start"); wait(2.2)
go("Open Another", 1.0); mark("panel")
let ser = await_("Serenity", role: nil, dialog: true); wait(1.0)  // an icon or a row, however the panel is set
move(to: centre(ser), 0.9); wait(0.25); click(); wait(0.7)
let openButton = await_("Open", dialog: true)
move(to: centre(openButton), 0.8); wait(0.22); click(); wait(0.5)
if window(true) != nil, let e = element { AXUIElementPerformAction(e, kAXPressAction as CFString) } // the panel can miss a posted click
mark("opened"); wait(2.6)
go("Start Using Nightkite", 1.0); mark("app"); wait(2.5)
move(to: CGPoint(x: pos.x - 500, y: pos.y - 300), 1.4); wait(3.0)
mark("end")
try! lines.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
p.terminate()
