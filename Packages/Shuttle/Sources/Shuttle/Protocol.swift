// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Swift side of `core/night-proto` (Rust). Kept by hand in step with it; ShuttleTests checks the bytes match.
public enum Wire {
    public static let protocolVersion: UInt32 = 26
    public static let maxFrame = 1 << 20
    public static let header = 9
    public static let cellBytes = 12
    public static let screenHeader = 12
    /// The daemon's `clamp_size` limits (core/night-proto).
    public static let maxSide = 1000, maxCells = 80_000

    public enum Kind: UInt8, Sendable {
        case control = 0, input = 1, screen = 2
    }

    public static func frame(_ kind: Kind, channel: UInt32 = 0, _ payload: Data) -> Data {
        var out = Data(capacity: header + payload.count)
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(kind.rawValue)
        withUnsafeBytes(of: channel.littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    public struct Frame: Sendable {
        public let kind: UInt8
        public let channel: UInt32
        public let payload: Data
    }

    public enum DecodeError: Error, Equatable { case tooLarge(Int) }

    /// Takes one frame off the front of `buffer` if it is complete; rejects an oversized length first.
    public static func takeFrame(_ buffer: inout Data) throws(DecodeError) -> Frame? {
        guard buffer.count >= header else { return nil }
        let start = buffer.startIndex
        let len = Int(buffer.u32(at: start))
        guard len <= maxFrame else { throw .tooLarge(len) }
        guard buffer.count >= header + len else { return nil }
        let frame = Frame(kind: buffer[start + 4], channel: buffer.u32(at: start + 5),
                          payload: Data(buffer[(start + header)..<(start + header + len)]))
        buffer.removeSubrange(start..<(start + header + len))
        return frame
    }
}

// MARK: - Control messages (JSON, tagged by "type", camelCase like serde's output)

public enum Agent: String, Decodable, Sendable, CaseIterable { case shell, claude, codex, acp }

/// An ACP agent Nightkite can start (core/night-proto `AcpAgent`): one it knows, or one you added.
public struct AcpAgent: Decodable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    /// The line that starts it in ACP mode.
    public let command: String
    /// You added it (and can remove it).
    public let custom: Bool
    /// Where its program is; nil when not found (or not looked for yet).
    public let found: String?
    /// How to install it, for one Nightkite knows.
    public let install: String?

    public init(id: String, name: String, command: String, custom: Bool = false, found: String? = nil, install: String? = nil) {
        (self.id, self.name, self.command, self.custom, self.found, self.install) = (id, name, command, custom, found, install)
    }

    private enum K: String, CodingKey { case id, name, command, custom, found, install }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        command = try c.decode(String.self, forKey: .command)
        custom = try c.decodeIfPresent(Bool.self, forKey: .custom) ?? false
        found = try c.decodeIfPresent(String.self, forKey: .found)
        install = try c.decodeIfPresent(String.self, forKey: .install)
    }
}

public struct Folder: Decodable, Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let path: String
    public let name: String
}

/// A session that mentions what was searched for: the words around the mention, all empty when only its title does.
public struct SearchHit: Decodable, Sendable, Equatable {
    public let session: String
    public let before: String
    public let hit: String
    public let after: String
}

/// A path in a folder, relative and `/`-separated. `status`: git's one letter (M, A, D, U untracked, C conflict).
public struct FileEntry: Decodable, Sendable, Equatable {
    public let path: String
    public let dir: Bool
    public let status: String?
    /// The sessions whose agent edited it since its last commit; empty when changed outside an agent.
    public let by: [String]

    public init(path: String, dir: Bool = false, status: String? = nil, by: [String] = []) {
        self.path = path
        self.dir = dir
        self.status = status
        self.by = by
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        dir = try c.decodeIfPresent(Bool.self, forKey: .dir) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status)
        by = try c.decodeIfPresent([String].self, forKey: .by) ?? []
    }

    private enum CodingKeys: String, CodingKey { case path, dir, status, by }
}

public enum SessionState: String, Decodable, Sendable { case starting, working, needsYou, idle, ended }

public struct Session: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let folder: UInt32
    public let agent: Agent
    public var title: String
    public var state: SessionState
    public var detail: String
    public var terminal: UInt32?
    public let created: UInt64
    public var active: UInt64
    public var archived: Bool
    /// Shown as chat rather than its terminal.
    public var chat: Bool
    /// For an ACP agent: which (an `AcpAgent` id).
    public var acp: String?
    /// For an ACP agent: its own id for the conversation.
    public var acpSession: String?

    private enum K: String, CodingKey { case id, folder, agent, title, state, detail, terminal, created, active, archived, chat, acp, acpSession }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        folder = try c.decode(UInt32.self, forKey: .folder)
        agent = try c.decode(Agent.self, forKey: .agent)
        title = try c.decode(String.self, forKey: .title)
        state = try c.decode(SessionState.self, forKey: .state)
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        terminal = try c.decodeIfPresent(UInt32.self, forKey: .terminal)
        created = try c.decode(UInt64.self, forKey: .created)
        active = try c.decode(UInt64.self, forKey: .active)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        chat = try c.decodeIfPresent(Bool.self, forKey: .chat) ?? false
        acp = try c.decodeIfPresent(String.self, forKey: .acp)
        acpSession = try c.decodeIfPresent(String.self, forKey: .acpSession)
    }
}

/// One thing in a chat (core/night-proto `ChatItem`).
public struct ChatItem: Sendable, Equatable, Identifiable, Decodable {
    public let id: UInt32
    public internal(set) var kind: Kind

    public enum Kind: Sendable, Equatable {
        case user(String)
        /// The agent's words; grows while it streams.
        case text(String)
        case tool(Tool)
        /// The agent's plan as it last wrote it; one per conversation.
        case plan([Todo])
        /// It needs you to sign in: run `command` in a terminal, then send again.
        case signIn(agent: String, command: String)
        /// It asks to use a tool; `allowed` once answered.
        case ask(request: String, tool: String, title: String, arg: String, allowed: Bool?)
        case meta(String)
        /// The agent thinking (may be empty when it keeps it to itself); `took` ms once done, 0 while thinking.
        case thinking(String, took: UInt32)
        /// A turn that went wrong, in words.
        case error(String)
    }

    /// A tool call.
    public struct Tool: Sendable, Equatable {
        public var tool: String
        /// What it's called on: a command, a file.
        public var arg: String
        /// Its outcome in a line, once done.
        public var result: String?
        public var failed: Bool
        /// An edit's lines, each "-" or "+" first; `added`/`removed` its whole size (`diff` may show only part).
        public var diff: [String]
        public var added: UInt32
        public var removed: UInt32
        /// What it's for, in the agent's words (a command's description).
        public var note: String
        /// A command's last lines of output.
        public var output: [String]
        /// When it started, Unix milliseconds on the Mac; 0 when not known.
        public var at: UInt64
        /// How long it took, in milliseconds, once done.
        public var took: UInt32

        public init(tool: String, arg: String, result: String? = nil, failed: Bool = false, diff: [String] = [], added: UInt32 = 0, removed: UInt32 = 0,
                    note: String = "", output: [String] = [], at: UInt64 = 0, took: UInt32 = 0) {
            (self.tool, self.arg, self.result, self.failed, self.diff, self.added, self.removed) = (tool, arg, result, failed, diff, added, removed)
            (self.note, self.output, self.at, self.took) = (note, output, at, took)
        }
    }

    public struct Todo: Sendable, Equatable, Decodable {
        public enum State: String, Sendable, Decodable { case pending, inProgress, completed }
        public let text: String
        public let state: State
        public init(text: String, state: State) { (self.text, self.state) = (text, state) }
    }

    /// When it was sent, Unix milliseconds: for your messages (0 when not known).
    public let sent: UInt64
    /// Small previews (base64 JPEG/PNG) of the images sent with your message.
    public let images: [String]

    public init(id: UInt32, kind: Kind, sent: UInt64 = 0, images: [String] = []) {
        self.id = id
        self.kind = kind
        self.sent = sent
        self.images = images
    }

    private enum K: String, CodingKey { case id, kind, sent, images, text, tool, arg, result, failed, diff, added, removed, note, output, at, took, todos, request, title, allowed, agent, command }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(UInt32.self, forKey: .id)
        sent = try c.decodeIfPresent(UInt64.self, forKey: .sent) ?? 0
        images = try c.decodeIfPresent([String].self, forKey: .images) ?? []
        let text = { try c.decodeIfPresent(String.self, forKey: .text) ?? "" }
        switch try c.decode(String.self, forKey: .kind) {
        case "user": kind = .user(try text())
        case "text": kind = .text(try text())
        case "tool":
            kind = .tool(Tool(tool: try c.decode(String.self, forKey: .tool), arg: try c.decodeIfPresent(String.self, forKey: .arg) ?? "",
                              result: try c.decodeIfPresent(String.self, forKey: .result), failed: try c.decodeIfPresent(Bool.self, forKey: .failed) ?? false,
                              diff: try c.decodeIfPresent([String].self, forKey: .diff) ?? [],
                              added: try c.decodeIfPresent(UInt32.self, forKey: .added) ?? 0, removed: try c.decodeIfPresent(UInt32.self, forKey: .removed) ?? 0,
                              note: try c.decodeIfPresent(String.self, forKey: .note) ?? "", output: try c.decodeIfPresent([String].self, forKey: .output) ?? [],
                              at: try c.decodeIfPresent(UInt64.self, forKey: .at) ?? 0, took: try c.decodeIfPresent(UInt32.self, forKey: .took) ?? 0))
        case "plan": kind = .plan(try c.decodeIfPresent([Todo].self, forKey: .todos) ?? [])
        case "signIn":
            kind = .signIn(agent: try c.decodeIfPresent(String.self, forKey: .agent) ?? "", command: try c.decodeIfPresent(String.self, forKey: .command) ?? "")
        case "ask":
            kind = .ask(request: try c.decode(String.self, forKey: .request), tool: try c.decode(String.self, forKey: .tool),
                        title: try c.decode(String.self, forKey: .title), arg: try c.decodeIfPresent(String.self, forKey: .arg) ?? "",
                        allowed: try c.decodeIfPresent(Bool.self, forKey: .allowed))
        case "meta": kind = .meta(try text())
        case "thinking": kind = .thinking(try text(), took: try c.decodeIfPresent(UInt32.self, forKey: .took) ?? 0)
        case "error": kind = .error(try text())
        default: kind = .meta("")  // a newer daemon's kind of item: shown as nothing
        }
    }
}

/// An image to send with a message: base64 data, and a small preview kept in the conversation.
public struct ChatImage: Sendable, Equatable {
    public var mediaType: String
    public var data: String
    public var preview: String
    public init(mediaType: String, data: String, preview: String = "") { (self.mediaType, self.data, self.preview) = (mediaType, data, preview) }
}

/// A model, effort level or permission mode an agent offers.
public struct ChatChoice: Sendable, Equatable, Hashable, Decodable, Identifiable {
    public let id: String
    public let name: String
    public let detail: String
    public init(id: String, name: String, detail: String = "") { (self.id, self.name, self.detail) = (id, name, detail) }
    private enum K: String, CodingKey { case id, name, detail }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        (id, name, detail) = (try c.decode(String.self, forKey: .id), try c.decode(String.self, forKey: .name), try c.decodeIfPresent(String.self, forKey: .detail) ?? "")
    }
}

/// A slash command or skill: `/name hint`.
public struct ChatCommand: Sendable, Equatable, Hashable, Decodable {
    public let name: String
    public let detail: String
    public let hint: String
    public init(name: String, detail: String = "", hint: String = "") { (self.name, self.detail, self.hint) = (name, detail, hint) }
    private enum K: String, CodingKey { case name, detail, hint }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        (name, detail, hint) = (try c.decode(String.self, forKey: .name), try c.decodeIfPresent(String.self, forKey: .detail) ?? "", try c.decodeIfPresent(String.self, forKey: .hint) ?? "")
    }
}

/// How full the context window is, and with what (largest first).
public struct ChatContext: Sendable, Equatable, Decodable {
    public struct Part: Sendable, Equatable, Decodable { public let name: String; public let tokens: UInt64
        public init(name: String, tokens: UInt64) { (self.name, self.tokens) = (name, tokens) } }
    public let used: UInt64
    public let max: UInt64
    public let parts: [Part]
    public init(used: UInt64, max: UInt64, parts: [Part] = []) { (self.used, self.max, self.parts) = (used, max, parts) }
    private enum K: String, CodingKey { case used, max, parts }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        (used, max, parts) = (try c.decode(UInt64.self, forKey: .used), try c.decode(UInt64.self, forKey: .max), try c.decodeIfPresent([Part].self, forKey: .parts) ?? [])
    }
    /// 0–1.
    public var fraction: Double { max == 0 ? 0 : min(1, Double(used) / Double(max)) }
}

/// What a chat's agent offers and what's chosen. Empty lists: it offers none. An empty choice: its default.
public struct ChatInfo: Sendable, Equatable, Decodable {
    public var models: [ChatChoice] = []
    public var model = ""
    public var efforts: [ChatChoice] = []
    public var effort = ""
    public var modes: [ChatChoice] = []
    public var mode = ""
    public var commands: [ChatCommand] = []
    public var context: ChatContext?
    public var images = false
    public init() {}
    private enum K: String, CodingKey { case models, model, efforts, effort, modes, mode, commands, context, images }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        models = try c.decodeIfPresent([ChatChoice].self, forKey: .models) ?? []
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        efforts = try c.decodeIfPresent([ChatChoice].self, forKey: .efforts) ?? []
        effort = try c.decodeIfPresent(String.self, forKey: .effort) ?? ""
        modes = try c.decodeIfPresent([ChatChoice].self, forKey: .modes) ?? []
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        commands = try c.decodeIfPresent([ChatCommand].self, forKey: .commands) ?? []
        context = try c.decodeIfPresent(ChatContext.self, forKey: .context)
        images = try c.decodeIfPresent(Bool.self, forKey: .images) ?? false
    }
}

public enum ClientMsg: Sendable, Equatable {
    case hello
    case open(program: String?, args: [String] = [], cwd: String?, cols: UInt16, rows: UInt16)
    case attach(id: UInt32)
    case detach(id: UInt32)
    case resize(id: UInt32, cols: UInt16, rows: UInt16)
    /// Moves the view through the terminal's history: `lines` up (positive) or down. Typing returns it to the bottom.
    case scroll(id: UInt32, lines: Int32)
    case close(id: UInt32)
    case peek(id: UInt32)
    case search(query: String, archived: Bool? = nil)
    case setArchiveAfter(days: UInt32)
    /// The permission mode new Claude sessions start in; empty: Claude's own default.
    case setNewMode(mode: String)
    /// Run `agent` from `path`; nil: find it on the PATH again.
    case setAgentPath(agent: Agent, path: String?)
    /// The folder moved: it keeps its id and sessions at `path`. Replies `folderChanged`.
    case moveFolder(id: UInt32, path: String)
    case subscribe
    case addFolder(path: String)
    case removeFolder(id: UInt32)
    /// `acp`: for `.acp`, which agent (an `AcpAgent` id).
    case newSession(folder: UInt32, agent: Agent, title: String? = nil, prompt: String? = nil, chat: Bool = false, acp: String? = nil, model: String? = nil, cols: UInt16, rows: UInt16)
    /// Look for the ACP agents again. Replies, and sends to all, `agents`.
    case findAgents
    /// Asks the installed Claude for its models again; `models` is the reply, and an event if they changed.
    case findModels
    /// Add an ACP agent by name and the line that starts it in ACP mode. Replies `agents`.
    case addAgent(name: String, command: String)
    /// Remove an ACP agent you added. Replies `agents`.
    case removeAgent(id: String)
    case resumeSession(id: String, cols: UInt16, rows: UInt16)
    case updateSession(id: String, title: String? = nil, archived: Bool? = nil)
    case endSession(id: String)
    case deleteSession(id: String)
    case watchFiles(folder: UInt32)
    case unwatchFiles(folder: UInt32)
    /// What changed in a file since its last commit: replies `done`, then `diffed`.
    case diff(folder: UInt32, path: String)
    /// The repository's commits: replies `done`, then `logged` (without them, if `tips` are still its tips).
    case log(folder: UInt32, tips: String? = nil)
    /// A commit's message and files: replies `done`, then `committed`.
    case commit(folder: UInt32, hash: String)
    /// What a commit changed in a file (`old`: its path before): replies `done`, then `diffed`.
    case commitDiff(folder: UInt32, hash: String, path: String, old: String? = nil)
    /// The repository's pull requests on GitHub, through `gh`: replies `done`, then `pullList`.
    case pulls(folder: UInt32)
    /// One pull request: replies `done`, then `pullRead`, and `pullFiles` once those are read too.
    case pull(folder: UInt32, number: Int)
    /// What a pull request, at commit `hash`, changes in a file: replies `done`, then `diffed` with that `commit`.
    case pullDiff(folder: UInt32, number: Int, hash: String, path: String)
    case chatAttach(session: String)
    case chatDetach(session: String)
    case chatSend(session: String, text: String, images: [ChatImage] = [])
    /// Change the model, effort or permission mode (nil: unchanged), from the next message.
    case chatSet(session: String, model: String? = nil, effort: String? = nil, mode: String? = nil)
    case chatAnswer(session: String, request: String, allow: Bool)
    case chatInterrupt(session: String)
    case setView(session: String, chat: Bool)
    /// Relay's switches and relay server (`token@host:port`, "" for none); nil leaves one as it is.
    case relaySet(connect: Bool? = nil, answer: Bool? = nil, server: String? = nil)
    /// A one-time pairing code: replies `relayOffer`.
    /// `name`: this Mac's name, put in the code for the device to show.
    case relayPair(name: String? = nil)
    /// Answers the pairing whose digits you compared.
    case relayConfirm(digits: String, accept: Bool)
    case relayForget(key: String)

    var json: [String: Any] {
        let null = NSNull()
        return switch self {
        case .hello: ["type": "hello", "version": Wire.protocolVersion]
        case let .open(program, args, cwd, cols, rows):
            ["type": "open", "program": program as Any? ?? null, "args": args, "cwd": cwd as Any? ?? null, "cols": cols, "rows": rows]
        case let .attach(id): ["type": "attach", "id": id]
        case let .detach(id): ["type": "detach", "id": id]
        case let .resize(id, cols, rows): ["type": "resize", "id": id, "cols": cols, "rows": rows]
        case let .scroll(id, lines): ["type": "scroll", "id": id, "lines": lines]
        case let .close(id): ["type": "close", "id": id]
        case let .peek(id): ["type": "peek", "id": id]
        case let .search(query, archived): ["type": "search", "query": query, "archived": archived as Any? ?? null]
        case .subscribe: ["type": "subscribe"]
        case let .setArchiveAfter(days): ["type": "setArchiveAfter", "days": days]
        case let .setNewMode(mode): ["type": "setNewMode", "mode": mode]
        case let .setAgentPath(agent, path): ["type": "setAgentPath", "agent": agent.rawValue, "path": path as Any? ?? null]
        case let .moveFolder(id, path): ["type": "moveFolder", "id": id, "path": path]
        case let .addFolder(path): ["type": "addFolder", "path": path]
        case let .removeFolder(id): ["type": "removeFolder", "id": id]
        case let .newSession(folder, agent, title, prompt, chat, acp, model, cols, rows):
            ["type": "newSession", "folder": folder, "agent": agent.rawValue, "title": title as Any? ?? null, "prompt": prompt as Any? ?? null,
             "chat": chat, "acp": acp as Any? ?? null, "model": model as Any? ?? null, "cols": cols, "rows": rows]
        case .findAgents: ["type": "findAgents"]
        case .findModels: ["type": "findModels"]
        case let .addAgent(name, command): ["type": "addAgent", "name": name, "command": command]
        case let .removeAgent(id): ["type": "removeAgent", "id": id]
        case let .resumeSession(id, cols, rows): ["type": "resumeSession", "id": id, "cols": cols, "rows": rows]
        case let .updateSession(id, title, archived):
            ["type": "updateSession", "id": id, "title": title as Any? ?? null, "archived": archived as Any? ?? null]
        case let .endSession(id): ["type": "endSession", "id": id]
        case let .deleteSession(id): ["type": "deleteSession", "id": id]
        case let .watchFiles(folder): ["type": "watchFiles", "folder": folder]
        case let .unwatchFiles(folder): ["type": "unwatchFiles", "folder": folder]
        case let .diff(folder, path): ["type": "diff", "folder": folder, "path": path]
        case let .log(folder, tips): ["type": "log", "folder": folder, "tips": tips ?? NSNull()]
        case let .commit(folder, hash): ["type": "commit", "folder": folder, "hash": hash]
        case let .commitDiff(folder, hash, path, old): ["type": "commitDiff", "folder": folder, "hash": hash, "path": path, "old": old ?? NSNull()]
        case let .pulls(folder): ["type": "pulls", "folder": folder]
        case let .pull(folder, number): ["type": "pull", "folder": folder, "number": number]
        case let .pullDiff(folder, number, hash, path): ["type": "pullDiff", "folder": folder, "number": number, "hash": hash, "path": path]
        case let .chatAttach(session): ["type": "chatAttach", "session": session]
        case let .chatDetach(session): ["type": "chatDetach", "session": session]
        case let .chatSend(session, text, images):
            ["type": "chatSend", "session": session, "text": text,
             "images": images.map { ["mediaType": $0.mediaType, "data": $0.data, "preview": $0.preview] }]
        case let .chatSet(session, model, effort, mode):
            ["type": "chatSet", "session": session, "model": model as Any? ?? null, "effort": effort as Any? ?? null, "mode": mode as Any? ?? null]
        case let .chatAnswer(session, request, allow): ["type": "chatAnswer", "session": session, "request": request, "allow": allow]
        case let .chatInterrupt(session): ["type": "chatInterrupt", "session": session]
        case let .setView(session, chat): ["type": "setView", "session": session, "chat": chat]
        case let .relaySet(connect, answer, server):
            ["type": "relaySet", "connect": connect as Any? ?? null, "answer": answer as Any? ?? null, "server": server as Any? ?? null]
        case let .relayPair(name): ["type": "relayPair", "name": name as Any? ?? null]
        case let .relayConfirm(digits, accept): ["type": "relayConfirm", "digits": digits, "accept": accept]
        case let .relayForget(key): ["type": "relayForget", "key": key]
        }
    }

    /// The control frame; `req` comes back in the reply.
    public func frame(req: UInt32? = nil) -> Data {
        var j = json
        if let req { j["req"] = req }
        let body = try! JSONSerialization.data(withJSONObject: j, options: [.sortedKeys])
        return Wire.frame(.control, body)
    }

    public var frame: Data { frame() }
}

/// One rate-limit window: `five_hour`, `seven_day`, or a model's own weekly window (`seven_day_opus`).
public struct Limit: Sendable, Equatable, Hashable, Decodable {
    public let window: String
    /// Percent used, 0–100.
    public let used: Double
    /// When it starts over.
    public let resetsAt: Date

    private enum K: String, CodingKey { case window, used, resetsAt }

    public init(window: String, used: Double, resetsAt: Date) {
        self.window = window
        self.used = used
        self.resetsAt = resetsAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        window = try c.decode(String.self, forKey: .window)
        used = try c.decode(Double.self, forKey: .used)
        resetsAt = Date(timeIntervalSince1970: TimeInterval(try c.decode(UInt64.self, forKey: .resetsAt)))
    }

    /// What's used now: nothing once the window has started over.
    public func used(at now: Date) -> Double { now >= resetsAt ? 0 : used }

    /// "Current session (5 hours)", "This week, all models", "This week, Opus".
    public var label: String {
        switch window {
        case "five_hour": return "Current session (5 hours)"
        case "seven_day": return "This week, all models"
        case let w where w.hasPrefix("seven_day_"): return "This week, " + w.dropFirst("seven_day_".count).capitalized
        default: return window.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// "Resets at 3:40 PM" today, "Resets Monday 9:00 AM" later on, "Started over" once it has.
    public func reset(at now: Date) -> String {
        guard resetsAt > now else { return "Started over" }
        let time = resetsAt.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(resetsAt, inSameDayAs: now) { return "Resets at \(time)" }
        return "Resets \(resetsAt.formatted(.dateTime.weekday(.wide))) \(time)"
    }

    /// In the order meters show them: the 5 hours, the week, then each model's week.
    public static func ordered(_ limits: [Limit]) -> [Limit] {
        let order = ["five_hour": 0, "seven_day": 1]
        return limits.sorted { (order[$0.window] ?? 2, $0.window) < (order[$1.window] ?? 2, $1.window) }
    }
}

/// A paired Relay device. `key`: its public key, hex.
public struct RelayDevice: Sendable, Equatable, Hashable, Decodable {
    public let name: String
    public let key: String
    public let added: UInt64
    public let online: Bool

    public init(name: String, key: String, added: UInt64, online: Bool) {
        (self.name, self.key, self.added, self.online) = (name, key, added, online)
    }
}

public enum DaemonMsg: Sendable, Equatable, Decodable {
    case hello(version: UInt32, pid: Int32)
    case opened(id: UInt32)
    case attached(id: UInt32)
    case exited(id: UInt32)
    case error(String)
    case state(folders: [Folder], sessions: [Session])
    case folderChanged(Folder)
    case folderRemoved(id: UInt32)
    case sessionChanged(Session)
    case sessionRemoved(id: String)
    case files(folder: UInt32, branch: String?, files: [FileEntry], truncated: Bool)
    /// A file's unified diff from its first `@@` on. `commit`: the one that made it (`commitDiff`); nil: not committed.
    case diffed(folder: UInt32, path: String, lines: [String], truncated: Bool, commit: String? = nil)
    /// A repository's commits, children before their parents; nil: as they were. `more`: it has older ones.
    /// `github`: its page there, if it has one.
    case logged(folder: UInt32, tips: String, commits: [Commit]?, more: Bool, github: String?, problem: String?)
    /// A commit's message after its first line, and its files. `truncated`: it changed more.
    case committed(folder: UInt32, hash: String, body: String, files: [ChangedFile], truncated: Bool, problem: String?)
    /// A repository's pull requests, latest first. `open`: how many are open in all. `github`: the repository's
    /// page there. `need`: what's missing to ask GitHub;
    /// `problem`: why there's nothing to show.
    case pullList(folder: UInt32, me: String, github: String, open: Int, pulls: [Pull], need: GhNeed?, problem: String?)
    case pullRead(folder: UInt32, number: Int, me: String, github: String, pull: PullDetail?, need: GhNeed?, problem: String?)
    /// What a pull request changes, at the commit `hash` of the `pullRead` before it; or why that can't be read.
    case pullFiles(folder: UInt32, number: Int, hash: String, PullDetail.Files)
    /// A chat's items: all of them when `reset`, else the changed and new ones.
    case chat(session: String, items: [ChatItem], reset: Bool)
    /// More of an item's words as they stream (`[ChatItem].add`).
    case chatAppend(session: String, item: UInt32, at: Int, text: String)
    /// What a chat's agent offers and what's chosen; how full its context is.
    case chatInfo(session: String, info: ChatInfo)
    /// A terminal's last lines as text.
    case peek(id: UInt32, lines: [String])
    case found(query: String, archived: Bool?, hits: [SearchHit])
    case prefs(archiveAfter: UInt32, agentPaths: [Agent: String], newMode: String)
    /// The ACP agents Nightkite can start.
    case agents([AcpAgent])
    /// The models Claude offers, and the one its default stands for.
    case models([ChatChoice], model: String)
    /// Claude's rate limits as last reported; `updated` 0 with none: never yet.
    case limits([Limit], updated: UInt64)
    /// Relay's state. `port`: nil while devices can't connect.
    /// `pairing`: the digits of the device waiting for an answer, while one is. `server`: the relay server set;
    /// `reached`: waiting on it now; `problem`: why the last try to reach it failed.
    case relay(connect: Bool, answer: Bool, port: UInt16?, devices: [RelayDevice], pairing: String? = nil,
               server: String? = nil, reached: Bool = false, problem: String? = nil)
    /// A pairing code for a QR code, good once until `expires` (Unix seconds).
    case relayOffer(url: String, expires: UInt64)
    /// A device used the code: accept only if it shows the same digits.
    case relayPairing(name: String, digits: String)
    case done

    private enum K: String, CodingKey { case type, github, version, pid, id, message, folders, sessions, folder, session, branch, files, truncated, path, items, reset, item, at, text, info, lines, query, hits, archived, archiveAfter, agentPaths, newMode, agents, models, model, limits, updated, connect, answer, port, devices, url, expires, name, digits, pairing, server, reached, problem, commit, commits, tips, more, hash, body, me, open, pulls, pull, need, number }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .type) {
        case "hello": self = .hello(version: try c.decode(UInt32.self, forKey: .version), pid: try c.decode(Int32.self, forKey: .pid))
        case "opened": self = .opened(id: try c.decode(UInt32.self, forKey: .id))
        case "attached": self = .attached(id: try c.decode(UInt32.self, forKey: .id))
        case "exited": self = .exited(id: try c.decode(UInt32.self, forKey: .id))
        case "error": self = .error((try? c.decode(String.self, forKey: .message)) ?? "unknown error")
        case "state": self = .state(folders: try c.decode([Folder].self, forKey: .folders), sessions: try c.decode([Session].self, forKey: .sessions))
        case "folderChanged": self = .folderChanged(try c.decode(Folder.self, forKey: .folder))
        case "folderRemoved": self = .folderRemoved(id: try c.decode(UInt32.self, forKey: .id))
        case "sessionChanged": self = .sessionChanged(try c.decode(Session.self, forKey: .session))
        case "sessionRemoved": self = .sessionRemoved(id: try c.decode(String.self, forKey: .id))
        case "files":
            self = .files(folder: try c.decode(UInt32.self, forKey: .folder), branch: try c.decodeIfPresent(String.self, forKey: .branch),
                          files: try c.decode([FileEntry].self, forKey: .files), truncated: try c.decode(Bool.self, forKey: .truncated))
        case "diffed":
            self = .diffed(folder: try c.decode(UInt32.self, forKey: .folder), path: try c.decode(String.self, forKey: .path),
                           lines: try c.decode([String].self, forKey: .lines), truncated: try c.decode(Bool.self, forKey: .truncated),
                           commit: try c.decodeIfPresent(String.self, forKey: .commit))
        case "logged":
            self = .logged(folder: try c.decode(UInt32.self, forKey: .folder), tips: try c.decode(String.self, forKey: .tips),
                           commits: try c.decodeIfPresent([Commit].self, forKey: .commits), more: try c.decode(Bool.self, forKey: .more),
                           github: try c.decodeIfPresent(String.self, forKey: .github), problem: try c.decodeIfPresent(String.self, forKey: .problem))
        case "committed":
            self = .committed(folder: try c.decode(UInt32.self, forKey: .folder), hash: try c.decode(String.self, forKey: .hash),
                              body: try c.decode(String.self, forKey: .body), files: try c.decode([ChangedFile].self, forKey: .files),
                              truncated: try c.decode(Bool.self, forKey: .truncated), problem: try c.decodeIfPresent(String.self, forKey: .problem))
        case "pullList":
            self = .pullList(folder: try c.decode(UInt32.self, forKey: .folder), me: try c.decode(String.self, forKey: .me), github: try c.decode(String.self, forKey: .github), open: try c.decode(Int.self, forKey: .open),
                             pulls: try c.decode([Pull].self, forKey: .pulls), need: try c.decodeIfPresent(GhNeed.self, forKey: .need), problem: try c.decodeIfPresent(String.self, forKey: .problem))
        case "pullFiles":
            self = .pullFiles(folder: try c.decode(UInt32.self, forKey: .folder), number: try c.decode(Int.self, forKey: .number), hash: try c.decode(String.self, forKey: .hash), try PullDetail.Files(from: decoder))
        case "pullRead":
            self = .pullRead(folder: try c.decode(UInt32.self, forKey: .folder), number: try c.decode(Int.self, forKey: .number), me: try c.decode(String.self, forKey: .me),
                             github: try c.decode(String.self, forKey: .github), pull: try c.decodeIfPresent(PullDetail.self, forKey: .pull), need: try c.decodeIfPresent(GhNeed.self, forKey: .need), problem: try c.decodeIfPresent(String.self, forKey: .problem))
        case "chat":
            self = .chat(session: try c.decode(String.self, forKey: .session), items: try c.decode([ChatItem].self, forKey: .items),
                         reset: try c.decode(Bool.self, forKey: .reset))
        case "chatAppend":
            self = .chatAppend(session: try c.decode(String.self, forKey: .session), item: try c.decode(UInt32.self, forKey: .item), at: try c.decode(Int.self, forKey: .at), text: try c.decode(String.self, forKey: .text))
        case "chatInfo": self = .chatInfo(session: try c.decode(String.self, forKey: .session), info: try c.decode(ChatInfo.self, forKey: .info))
        case "peek": self = .peek(id: try c.decode(UInt32.self, forKey: .id), lines: try c.decode([String].self, forKey: .lines))
        case "prefs":
            let paths = try c.decodeIfPresent([String: String].self, forKey: .agentPaths) ?? [:]
            self = .prefs(archiveAfter: try c.decode(UInt32.self, forKey: .archiveAfter),
                          agentPaths: Dictionary(uniqueKeysWithValues: paths.compactMap { k, v in Agent(rawValue: k).map { ($0, v) } }),
                          newMode: try c.decodeIfPresent(String.self, forKey: .newMode) ?? "")
        case "agents": self = .agents(try c.decode([AcpAgent].self, forKey: .agents))
        case "models": self = .models(try c.decode([ChatChoice].self, forKey: .models), model: try c.decode(String.self, forKey: .model))
        case "found":
            self = .found(query: try c.decode(String.self, forKey: .query), archived: try c.decodeIfPresent(Bool.self, forKey: .archived),
                          hits: try c.decode([SearchHit].self, forKey: .hits))
        case "limits": self = .limits(try c.decode([Limit].self, forKey: .limits), updated: try c.decode(UInt64.self, forKey: .updated))
        case "relay":
            self = .relay(connect: try c.decode(Bool.self, forKey: .connect), answer: try c.decode(Bool.self, forKey: .answer),
                          port: try c.decodeIfPresent(UInt16.self, forKey: .port), devices: try c.decode([RelayDevice].self, forKey: .devices),
                          pairing: try c.decodeIfPresent(String.self, forKey: .pairing), server: try c.decodeIfPresent(String.self, forKey: .server),
                          reached: try c.decodeIfPresent(Bool.self, forKey: .reached) ?? false, problem: try c.decodeIfPresent(String.self, forKey: .problem))
        case "relayOffer": self = .relayOffer(url: try c.decode(String.self, forKey: .url), expires: try c.decode(UInt64.self, forKey: .expires))
        case "relayPairing": self = .relayPairing(name: try c.decode(String.self, forKey: .name), digits: try c.decode(String.self, forKey: .digits))
        case "done": self = .done
        case let t: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown message \(t)")
        }
    }

    public init?(json data: Data) {
        guard let m = try? JSONDecoder().decode(DaemonMsg.self, from: data) else { return nil }
        self = m
    }
}

/// A daemon message with the `req` of the request it answers (nil for events).
public struct Reply: Sendable, Decodable {
    public let req: UInt32?
    public let msg: DaemonMsg

    private enum K: String, CodingKey { case req }

    public init(from decoder: any Decoder) throws {
        req = try decoder.container(keyedBy: K.self).decodeIfPresent(UInt32.self, forKey: .req)
        msg = try DaemonMsg(from: decoder)
    }

    public init(req: UInt32?, msg: DaemonMsg) {
        self.req = req
        self.msg = msg
    }

    /// A reply this build can't decode (a newer daemon's message) still answers its request, as an error.
    public init?(json data: Data) {
        if let r = try? JSONDecoder().decode(Reply.self, from: data) {
            self = r
        } else if let req = (try? JSONDecoder().decode(Req.self, from: data))?.req {
            self.init(req: req, msg: .error("Unreadable reply from Nightkite’s core"))
        } else {
            return nil
        }
    }

    private struct Req: Decodable { let req: UInt32? }
}

// MARK: - Screens

/// One terminal cell as sent: codepoint, fg, bg (RGB or a palette slot in byte 0), flags.
public struct Cell: Sendable, Equatable {
    public var ch: UInt32 = 32
    public var fg: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var bg: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var flags: UInt16 = 0
    public init() {}

    public static func == (a: Cell, b: Cell) -> Bool {
        a.ch == b.ch && a.flags == b.flags && a.fg == b.fg && a.bg == b.bg
    }

    public enum Flag {
        public static let fgIndexed: UInt16 = 1 << 0, fgRGB: UInt16 = 1 << 1
        public static let bgIndexed: UInt16 = 1 << 2, bgRGB: UInt16 = 1 << 3
        public static let bold: UInt16 = 1 << 4, italic: UInt16 = 1 << 5, underline: UInt16 = 1 << 6
        public static let inverse: UInt16 = 1 << 7, dim: UInt16 = 1 << 8, strikeout: UInt16 = 1 << 9
        public static let hidden: UInt16 = 1 << 10, wide: UInt16 = 1 << 11, wideSpacer: UInt16 = 1 << 12
    }
}

/// A terminal's visible grid, patched in place by screen frames.
public struct Grid: Sendable {
    public private(set) var cols = 0
    public private(set) var rows = 0
    public private(set) var cells: [Cell] = []
    public private(set) var cursor: (col: Int, row: Int) = (0, 0)
    public private(set) var cursorVisible = true
    /// The terminal's modes, for sending the right bytes (`Modes`).
    public private(set) var modes: Modes = []

    /// What the program running in the terminal has asked for (the daemon's `night_proto::modes`).
    public struct Modes: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Arrow keys send `ESC O A`, not `ESC [ A` (DECCKM).
        public static let appCursor = Modes(rawValue: 1)
        /// Paste is wrapped in `ESC [200~` … `ESC [201~`.
        public static let bracketedPaste = Modes(rawValue: 2)
        /// The program wants mouse events, so the wheel is reported to it.
        public static let mouse = Modes(rawValue: 4)
        /// …in SGR encoding (1006).
        public static let sgrMouse = Modes(rawValue: 8)
        /// A full-screen program on the alternate screen: no history to scroll.
        public static let altScreen = Modes(rawValue: 16)
        /// The view is scrolled back into the history.
        public static let scrolled = Modes(rawValue: 32)
    }

    public init() {}

    /// Applies one screen payload. Returns false if it was malformed, and then leaves the grid unchanged.
    /// Sizes are checked against the daemon's own limits (`clamp_size`), so a bad frame can't allocate billions of cells.
    @discardableResult
    public mutating func apply(_ p: Data) -> Bool {
        p.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard raw.count >= Wire.screenHeader else { return false }
            let u16 = { (at: Int) in Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
            let cols = u16(0), rows = u16(2), count = u16(10)
            guard (1...Wire.maxSide).contains(cols), (1...Wire.maxSide).contains(rows), cols * rows <= Wire.maxCells,
                  count <= rows else { return false }
            let lineLen = 2 + cols * Wire.cellBytes
            guard raw.count == Wire.screenHeader + count * lineLen,
                  (0..<count).allSatisfy({ u16(Wire.screenHeader + $0 * lineLen) < rows }) else { return false }

            if cols != self.cols || rows != self.rows {
                self.cols = cols; self.rows = rows
                cells = Array(repeating: Cell(), count: cols * rows)
            }
            cursor = (min(u16(4), cols - 1), min(u16(6), rows - 1))
            cursorVisible = raw[8] & 1 != 0
            modes = Modes(rawValue: raw[8] >> 2)
            for n in 0..<count {
                let at = Wire.screenHeader + n * lineLen
                let row = u16(at)
                for c in 0..<cols {
                    let o = at + 2 + c * Wire.cellBytes
                    var cell = Cell()
                    cell.ch = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    cell.fg = (raw[o + 4], raw[o + 5], raw[o + 6])
                    cell.bg = (raw[o + 7], raw[o + 8], raw[o + 9])
                    cell.flags = UInt16(u16(o + 10))
                    cells[row * cols + c] = cell
                }
            }
            return true
        }
    }

    /// Row text, for tests and accessibility.
    public func text(row: Int) -> String {
        guard row < rows else { return "" }
        return String(String.UnicodeScalarView(cells[(row * cols)..<((row + 1) * cols)].compactMap { Unicode.Scalar($0.ch) }))
    }
}

extension Data {
    func u32(at i: Index) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}

public extension [ChatItem] {
    /// Adds streamed words to `item`, if it has exactly the `at` bytes they follow; otherwise the finished item corrects it.
    mutating func add(_ more: String, to item: UInt32, at: Int) {
        guard let i = lastIndex(where: { $0.id == item }) else { return }
        switch self[i].kind {
        case let .text(t) where t.utf8.count == at: self[i].kind = .text(t + more)
        case let .thinking(t, took) where t.utf8.count == at: self[i].kind = .thinking(t + more, took: took)
        default: break
        }
    }
}
