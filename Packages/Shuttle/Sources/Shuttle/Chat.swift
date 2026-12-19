// SPDX-License-Identifier: Apache-2.0
import Foundation

/// How a chat reads, on the Mac and the phone alike: its items, with a run of tool calls folded into one.
public struct Block: Identifiable, Equatable, Sendable {
    public let id: UInt32  // the first item's
    public let kind: Kind

    public enum Kind: Equatable, Sendable {
        /// Your message, when you sent it (Unix ms; 0 when not known), and previews of its images.
        case user(String, sent: UInt64, images: [String])
        case text(String), meta(String)
        /// The agent thinking; `took` ms once done (0: still thinking, or not known).
        case thinking(String, took: UInt32)
        /// A turn that went wrong.
        case error(String)
        /// A question you answered, as a line: what it was about and whether you allowed it.
        case answered(allowed: Bool, what: String)
        /// The end of a turn: how long it worked (and on which model), and the reply's words, to copy.
        case footer(String, reply: String)
        case tools([ChatItem.Tool])
        case edit(arg: String, diff: [String], added: UInt32, removed: UInt32, failed: Bool)
        case ask(request: String, tool: String, title: String, arg: String)
        /// It needs you to sign in (`command`, run in a terminal), then to send again.
        case signIn(agent: String, command: String)
    }

    public static func from(_ items: [ChatItem]) -> [Block] {
        var out: [Block] = []
        for it in items {
            switch it.kind {
            case let .user(t): out.append(Block(id: it.id, kind: .user(t, sent: it.sent, images: it.images)))
            case let .text(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .text(t))) }
            case let .meta(t) where t.hasPrefix("Worked for"):
                out.append(Block(id: it.id, kind: .footer(t, reply: reply(since: out))))
            case let .meta(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .meta(t))) }
            case let .thinking(t, took): out.append(Block(id: it.id, kind: .thinking(t, took: took)))
            case let .error(t): out.append(Block(id: it.id, kind: .error(t)))
            case let .tool(t) where !t.diff.isEmpty:
                out.append(Block(id: it.id, kind: .edit(arg: t.arg, diff: t.diff, added: t.added, removed: t.removed, failed: t.failed)))
            case let .tool(t):
                if case let .tools(run) = out.last?.kind, let first = out.last?.id {
                    out[out.count - 1] = Block(id: first, kind: .tools(run + [t]))
                } else {
                    out.append(Block(id: it.id, kind: .tools([t])))
                }
            case .plan: break  // pinned above the composer, not in the conversation (`Block.plan`)
            case let .signIn(agent, command): out.append(Block(id: it.id, kind: .signIn(agent: agent, command: command)))
            case let .ask(request, tool, title, arg, allowed):
                switch allowed {
                case nil: out.append(Block(id: it.id, kind: .ask(request: request, tool: tool, title: title, arg: arg)))
                case let a?: out.append(Block(id: it.id, kind: .answered(allowed: a, what: arg.isEmpty ? tool : arg)))
                }
            }
        }
        return out
    }

    /// The agent's words since your last message, for copying a reply.
    private static func reply(since blocks: [Block]) -> String {
        var parts: [String] = []
        for b in blocks.reversed() {
            if case .user = b.kind { break }
            if case let .text(t) = b.kind { parts.append(t) }
        }
        return parts.reversed().joined(separator: "\n\n")
    }

    /// The SF Symbol for a tool, so a list of steps scans by shape.
    public static func glyph(_ tool: String) -> String {
        switch group(tool) {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Edit": "square.and.pencil"
        case "Search": "magnifyingglass"
        case "WebSearch", "WebFetch": "globe"
        case "Agent": "person.2"
        default: "wrench.and.screwdriver"
        }
    }

    /// Token counts as people read them: "950", "53k", "1M".
    public static func tokens(_ n: UInt64) -> String {
        if n >= 1_000_000 { let m = Double(n) / 1_000_000; return m == m.rounded() ? "\(Int(m))M" : String(format: "%.1fM", m) }
        if n >= 10_000 { return "\(n / 1000)k" }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    /// The commands whose names match what's typed after `/`, prefix matches first.
    public static func commands(_ all: [ChatCommand], matching q: String) -> [ChatCommand] {
        let q = q.lowercased()
        guard !q.isEmpty else { return all }
        let prefix = all.filter { $0.name.lowercased().hasPrefix(q) }
        return prefix + all.filter { !$0.name.lowercased().hasPrefix(q) && $0.name.lowercased().contains(q) }
    }

    /// The plan to pin above the composer: the agent's latest, while it has steps left, or until the turn that
    /// finished it ends (so it doesn't leave just as the last words come in).
    public static func plan(_ items: [ChatItem], working: Bool = false) -> [ChatItem.Todo]? {
        for it in items.reversed() {
            if case let .plan(todos) = it.kind { return working || todos.contains { $0.state != .completed } ? todos : nil }
        }
        return nil
    }

    /// A run of steps in a line, in the order they first happened: "Ran 2 commands, read a file, searched".
    /// Only what's done: a step still running, or waiting for you to allow it, hasn't happened. Alone, it's just named.
    public static func summary(_ run: [ChatItem.Tool]) -> String {
        let done = run.filter { $0.result != nil }
        if done.isEmpty, let t = run.first {
            return switch group(t.tool) {
            case "Bash": "A command"
            case "Read": "A file"
            case "Edit": (t.arg as NSString).lastPathComponent
            case "Search": "A search"
            case "WebSearch": "A web search"
            case "WebFetch": "A web page"
            case "Agent": "An agent"
            default: t.tool
            }
        }
        var order: [String] = []
        var groups: [String: [ChatItem.Tool]] = [:]
        for t in done {
            let g = group(t.tool)
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(t)
        }
        let parts = order.map { g -> String in
            let ts = groups[g] ?? []
            let n = ts.count
            switch g {
            case "Bash": return n == 1 ? "ran a command" : "ran \(n) commands"
            case "Read": return n == 1 ? "read a file" : "read \(n) files"
            case "Edit": return n == 1 ? "edited \((ts[0].arg as NSString).lastPathComponent)" : "edited \(n) files"
            case "Search": return "searched"
            case "WebSearch": return "searched the web"
            case "WebFetch": return n == 1 ? "read a web page" : "read \(n) web pages"
            case "Agent": return n == 1 ? "asked an agent" : "asked \(n) agents"
            default: return n == 1 ? "used \(g)" : "used \(g) \(n) times"
            }
        }
        let line = parts.joined(separator: ", ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    private static func group(_ tool: String) -> String {
        switch tool {
        case "Grep", "Glob": "Search"
        case "Task", "Agent": "Agent"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": "Edit"
        default: tool
        }
    }

    /// How long a run took, first step's start to last step's end: "1m 12s". Nil when its times aren't known.
    public static func duration(_ run: [ChatItem.Tool]) -> String? {
        // Still running: the live line says how long it's been going.
        guard let first = run.first, let last = run.last, first.at > 0, last.result != nil else { return nil }
        // The latest end, not the last step's: steps can run side by side.
        let end = run.filter { $0.at > 0 }.map { Int64($0.at) + Int64($0.took) }.max() ?? 0
        let start = Int64(first.at)
        return end >= start ? took(Double(end - start) / 1000) : nil
    }

    /// When you sent a message, as people say it: "Just now", "54 minutes ago", "Yesterday at 16:20", "12 Dec at 9:05".
    public static func when(_ sent: UInt64, now: Date = .now) -> String? {
        guard sent > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(sent) / 1000)
        let secs = now.timeIntervalSince(date)
        if secs < 60 { return "Just now" }
        if secs < 3600 { let m = Int(secs / 60); return m == 1 ? "1 minute ago" : "\(m) minutes ago" }
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if cal.isDate(date, inSameDayAs: now) { let h = Int(secs / 3600); return h == 1 ? "1 hour ago" : "\(h) hours ago" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "Yesterday at \(time)" }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))) at \(time)"
    }

    /// Seconds as "8s" or "1m 12s".
    public static func took(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 60 ? "\(s / 60)m \(String(format: "%02d", s % 60))s" : "\(s)s"
    }

    /// What a step is doing, in words: the agent's own description of a command, else what it's on.
    public static func doing(_ t: ChatItem.Tool) -> String {
        if !t.note.isEmpty { return t.note }
        let name = (t.arg as NSString).lastPathComponent
        switch group(t.tool) {
        case "Bash": return t.arg.isEmpty ? "Running a command" : "Running \(t.arg)"
        case "Read": return "Reading \(name)"
        case "Edit": return "Editing \(name)"
        case "Search": return "Searching \(t.arg)"
        case "WebSearch": return "Searching the web for \(t.arg)"
        case "WebFetch": return "Reading \(t.arg)"
        case "Agent": return t.arg.isEmpty ? "Asking an agent" : t.arg
        default: return "Using \(t.tool)"
        }
    }

    /// Short names for tools, so they fit a row ("Search", not "Grep"). A command is "Ran".
    public static func toolName(_ tool: String) -> String {
        switch tool {
        case "Bash": "Ran"
        case "Grep", "Glob": "Search"
        case "WebFetch", "WebSearch": "Web"
        case "Task", "Agent": "Agent"
        case "TodoWrite": "Plan"
        case "MultiEdit", "NotebookEdit": "Edit"
        default: tool
        }
    }
}
