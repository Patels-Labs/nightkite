import Foundation

/// How a chat reads, on the Mac and the phone alike: its items, with a run of tool calls folded into one.
public struct Block: Identifiable, Equatable, Sendable {
    public let id: UInt32  // the first item's
    public let kind: Kind

    public enum Kind: Equatable, Sendable {
        case user(String), text(String), meta(String)
        case tools([ChatItem])
        case edit(arg: String, diff: [String], added: UInt32, removed: UInt32, failed: Bool)
        case ask(request: String, tool: String, title: String, arg: String)
    }

    public static func from(_ items: [ChatItem]) -> [Block] {
        var out: [Block] = []
        for it in items {
            switch it.kind {
            case let .user(t): out.append(Block(id: it.id, kind: .user(t)))
            case let .text(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .text(t))) }
            case let .meta(t): if !t.isEmpty { out.append(Block(id: it.id, kind: .meta(t))) }
            case let .tool(_, arg, _, failed, diff, added, removed) where !diff.isEmpty:
                out.append(Block(id: it.id, kind: .edit(arg: arg, diff: diff, added: added, removed: removed, failed: failed)))
            case .tool:
                if case let .tools(run) = out.last?.kind, let first = out.last?.id {
                    out[out.count - 1] = Block(id: first, kind: .tools(run + [it]))
                } else {
                    out.append(Block(id: it.id, kind: .tools([it])))
                }
            case let .ask(request, tool, title, arg, allowed):
                switch allowed {
                case nil: out.append(Block(id: it.id, kind: .ask(request: request, tool: tool, title: title, arg: arg)))
                case false?: out.append(Block(id: it.id, kind: .meta("Denied: \(arg.isEmpty ? tool : arg)")))
                case true?: break  // the tool's own row says what happened
                }
            }
        }
        return out
    }

    /// Short names for tools, so they fit a row ("Search", not "Grep").
    public static func toolName(_ tool: String) -> String {
        switch tool {
        case "Grep", "Glob": "Search"
        case "WebFetch", "WebSearch": "Web"
        case "Task", "Agent": "Agent"
        case "TodoWrite": "Plan"
        case "MultiEdit", "NotebookEdit": "Edit"
        default: tool
        }
    }
}
