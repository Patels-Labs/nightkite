// SPDX-License-Identifier: Apache-2.0
import Foundation
import Observation
import Shuttle

/// The phone's window onto a Mac: a live copy of its folders, sessions, chats and terminal screens, kept current
/// over the Relay link, and the requests the phone may make. The Mac is the source of truth; this mirrors it.
@MainActor @Observable
public final class Remote {
    public enum Link: Equatable {
        case connecting
        /// How it got there, in words: "direct over Tailscale", "through your relay".
        case online(String)
        case offline(String)
    }

    /// Reaches the Mac: a connection that has said hello, and how it got there.
    public typealias Dial = @Sendable () async throws -> (DaemonConnection, String)

    public let macName: String
    public private(set) var link: Link = .connecting
    public private(set) var folders: [Folder] = []
    public private(set) var sessions: [Session] = []
    /// The ACP agents the Mac can start (Antigravity, …), so a session can be called by its agent's name.
    public private(set) var agents: [AcpAgent] = []
    public private(set) var chats: [String: [ChatItem]] = [:]
    /// What each followed chat's agent offers (models, effort, modes, commands) and how full its context is.
    public private(set) var chatInfo: [String: ChatInfo] = [:]
    public private(set) var grids: [UInt32: Shuttle.Grid] = [:]
    /// Claude's rate-limit windows, as the Mac's meters show them.
    public private(set) var limits: [Limit] = []
    /// Each watched folder's files and branch: what's changed since the last commit, and which session changed it.
    public private(set) var files: [UInt32: FolderFiles] = [:]
    /// Something the Mac said without being asked (typing refused, say), shown for a few seconds.
    public private(set) var notice: String?

    @ObservationIgnored private let dial: Dial?
    @ObservationIgnored private var conn: DaemonConnection?
    @ObservationIgnored private var nextReq: UInt32 = 0
    @ObservationIgnored private var pending: [UInt32: CheckedContinuation<DaemonMsg, Never>] = [:]
    @ObservationIgnored private var closed: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var followed: [String: Int] = [:]
    @ObservationIgnored private var watched: [UInt32: Int] = [:]
    @ObservationIgnored private var watchedFolders: [UInt32: Int] = [:]
    /// Diffs asked for and not yet come: the Mac answers `done`, then sends the `diffed` on its own.
    @ObservationIgnored private var diffWaiters: [String: [CheckedContinuation<DaemonMsg, Never>]] = [:]
    @ObservationIgnored private var running = false
    /// Counts `start`s: a loop from before a `stop` sees a newer number and ends, so only one ever runs.
    @ObservationIgnored private var generation = 0

    public init(macName: String, dial: Dial?) {
        self.macName = macName
        self.dial = dial
    }

    /// Set when this is the demo: it answers in the Mac's place.
    @ObservationIgnored private var demo: DemoMac?
    public var isDemo: Bool { demo != nil }

    /// A made-up Mac with sample sessions, to try the app before pairing.
    public static func demo(beat: Duration = .seconds(1)) -> Remote {
        let r = Remote(macName: "Demo Mac", dial: nil)
        r.demo = DemoMac(r, beat: beat)
        r.demo?.fill()
        return r
    }

    // MARK: Connection

    /// Keeps the link up (trying again from 1 s, doubling to 15 s) until `stop`. Call when the app comes forward.
    public func start() {
        guard !running, let dial else { return }
        running = true
        generation += 1
        let mine = generation
        let current = { [unowned self] in running && generation == mine }
        Task {
            var wait = 1.0
            while current() {
                link = .connecting
                do {
                    let (c, via) = try await dial()
                    guard current() else { c.close(); return }
                    let since = Date()
                    await hold(c, via: via)
                    // Back off again only if it held; one that drops at once shouldn't be redialled every second.
                    if Date().timeIntervalSince(since) > 10 { wait = 1 }
                } catch {
                    guard current() else { return }
                    link = .offline(Self.words(error))
                }
                guard current() else { return }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, 15)
            }
        }
    }

    /// Drops the link. Call when the app goes to the background: a socket isn't to be trusted across a suspension.
    public func stop() {
        running = false
        conn?.close()
    }

    /// Runs one connection until it closes.
    private func hold(_ c: DaemonConnection, via: String) async {
        conn = c
        link = .online(via)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            closed = done
            c.start(onFrame: { f in
                let payload = f.payload, channel = f.channel
                if f.kind == Wire.Kind.screen.rawValue {
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.screen(channel, payload) } }
                } else if f.kind == Wire.Kind.control.rawValue, let r = Reply(json: payload) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.receive(r) } }
                }
            }, onClose: {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.lost(c) } }
            })
            c.send(ClientMsg.subscribe.frame(req: 0))
            for s in followed.keys { c.send(ClientMsg.chatAttach(session: s).frame(req: 0)) }
            for t in watched.keys { c.send(ClientMsg.attach(id: t).frame(req: 0)) }
            for f in watchedFolders.keys { c.send(ClientMsg.watchFiles(folder: f).frame(req: 0)) }
        }
    }

    /// A connection closed. One that isn't the current one any more (a `stop` came between) changes nothing.
    private func lost(_ c: DaemonConnection) {
        guard conn === c else { return }
        conn = nil
        for p in pending.values { p.resume(returning: .error("Lost the connection to \(macName)")) }
        pending = [:]
        for w in diffWaiters.values.joined() { w.resume(returning: .error("Lost the connection to \(macName)")) }
        diffWaiters = [:]
        if running { link = .connecting }
        closed?.resume()
        closed = nil
    }

    static func words(_ error: any Error) -> String {
        switch error {
        case let e as ShuttleError:
            if case .versionMismatch = e { return "Nightkite on your Mac is a different version. Update both to the same one." }
            return e.description
        default: return (error as NSError).localizedDescription
        }
    }

    // MARK: Requests

    /// Sends a request and waits for its reply; without a link, the reply is an error.
    @discardableResult
    public func request(_ msg: ClientMsg) async -> DaemonMsg {
        if let demo { return demo.answer(msg) }
        guard let conn else { return .error("Not connected to \(macName)") }
        nextReq &+= 1
        let req = nextReq
        return await withCheckedContinuation { reply in
            pending[req] = reply
            conn.send(msg.frame(req: req))
        }
    }

    /// The error a request came back with, if any.
    private func failure(_ msg: ClientMsg) async -> String? {
        if case let .error(m) = await request(msg) { return m }
        return nil
    }

    public func send(_ text: String, to session: String, images: [ChatImage] = []) async -> String? { await failure(.chatSend(session: session, text: text, images: images)) }
    /// Changes the model, effort or permission mode, from the next message.
    public func set(_ session: String, model: String? = nil, effort: String? = nil, mode: String? = nil) async -> String? {
        await failure(.chatSet(session: session, model: model, effort: effort, mode: mode))
    }
    public func answer(_ request: String, allow: Bool, in session: String) async -> String? { await failure(.chatAnswer(session: session, request: request, allow: allow)) }
    public func interrupt(_ session: String) async -> String? { await failure(.chatInterrupt(session: session)) }
    public func setView(_ session: String, chat: Bool) async -> String? { await failure(.setView(session: session, chat: chat)) }
    public func resume(_ session: String) async -> String? { await failure(.resumeSession(id: session, cols: Self.cols, rows: Self.rows)) }
    public func end(_ session: String) async -> String? { await failure(.endSession(id: session)) }

    /// A changed file's diff: unified-diff lines from the first hunk on, or why there's nothing to show.
    public func diff(_ path: String, in folder: UInt32) async -> Result<(lines: [String], truncated: Bool), Refusal> {
        var reply = await request(.diff(folder: folder, path: path))
        if case .done = reply {
            let key = "\(folder)/\(path)"
            reply = await withCheckedContinuation { diffWaiters[key, default: []].append($0) }
        }
        switch reply {
        case let .diffed(_, _, lines, truncated): return .success((lines, truncated))
        case let .error(m): return .failure(Refusal(message: m))
        default: return .failure(Refusal(message: "\(macName) sent no diff"))
        }
    }

    /// Starts an agent. Its terminal is sized like a Mac window's, not the phone's: it's the Mac's terminal.
    public func start(in folder: UInt32, agent: Agent, prompt: String, chat: Bool, acp: String? = nil) async -> Result<Session, Refusal> {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        switch await request(.newSession(folder: folder, agent: agent, prompt: prompt.isEmpty ? nil : prompt, chat: chat, acp: acp, cols: Self.cols, rows: Self.rows)) {
        case let .sessionChanged(s): return .success(s)
        case let .error(m): return .failure(Refusal(message: m))
        default: return .failure(Refusal(message: "\(macName) didn't start it"))
        }
    }

    static let cols: UInt16 = 100, rows: UInt16 = 32

    /// A session's agent as people call it: an ACP agent by its own name.
    public func name(of s: Session) -> String {
        s.agent == .acp ? agents.first { $0.id == s.acp }?.name ?? s.agent.name : s.agent.name
    }

    /// The line under its title, with its agent's own name.
    public func line(_ s: Session) -> String {
        s.agent == .acp ? s.line.replacingOccurrences(of: s.agent.name, with: name(of: s), options: .anchored) : s.line
    }

    /// Keystrokes to a terminal.
    /// ponytail: writes on the main thread to a blocking socket; a stalled link that fills its buffer would stall
    /// the UI too. Move writes to a queue if that shows.
    public func input(_ bytes: Data, to terminal: UInt32) {
        if isDemo { tell("This is a demo, so typing goes nowhere") }
        conn?.input(bytes, to: terminal)
    }

    // MARK: Following

    /// Keeps `chats[session]` current until a matching `unfollow`.
    public func follow(_ session: String) {
        followed[session, default: 0] += 1
        if followed[session] == 1 { conn?.send(ClientMsg.chatAttach(session: session).frame(req: 0)) }
    }

    public func unfollow(_ session: String) {
        guard let n = followed[session] else { return }
        if n > 1 { followed[session] = n - 1; return }
        followed[session] = nil
        chats[session] = nil
        chatInfo[session] = nil
        conn?.send(.chatDetach(session: session))
    }

    /// Keeps `grids[terminal]` current until a matching `unwatch`. Screens come only while someone looks.
    public func watch(_ terminal: UInt32) {
        watched[terminal, default: 0] += 1
        if watched[terminal] == 1 { conn?.send(ClientMsg.attach(id: terminal).frame(req: 0)) }
    }

    public func unwatch(_ terminal: UInt32) {
        guard let n = watched[terminal] else { return }
        if n > 1 { watched[terminal] = n - 1; return }
        watched[terminal] = nil
        grids[terminal] = nil
        conn?.send(.detach(id: terminal))
    }

    /// Keeps `files[folder]` current until a matching `unwatchFiles`.
    public func watchFiles(_ folder: UInt32) {
        watchedFolders[folder, default: 0] += 1
        if watchedFolders[folder] == 1 { conn?.send(ClientMsg.watchFiles(folder: folder).frame(req: 0)) }
    }

    public func unwatchFiles(_ folder: UInt32) {
        guard let n = watchedFolders[folder] else { return }
        if n > 1 { watchedFolders[folder] = n - 1; return }
        watchedFolders[folder] = nil
        // What it last showed stays (going from a folder to a diff and back needn't flash empty); it's not kept current.
        conn?.send(.unwatchFiles(folder: folder))
    }

    // MARK: Mirror

    func screen(_ terminal: UInt32, _ payload: Data) {
        guard watched[terminal] != nil else { return }
        grids[terminal, default: Shuttle.Grid()].apply(payload)
    }

    private func receive(_ r: Reply) {
        apply(r.msg)
        if let req = r.req, req != 0, let p = pending.removeValue(forKey: req) {
            p.resume(returning: r.msg)
        } else if r.req == nil, case let .error(m) = r.msg {
            tell(m)
        }
    }

    private func tell(_ m: String) {
        notice = m
        Task {
            try? await Task.sleep(for: .seconds(4))
            if notice == m { notice = nil }
        }
    }

    func apply(_ msg: DaemonMsg) {
        switch msg {
        case let .state(f, s):
            folders = f
            sessions = s
        case let .folderChanged(f):
            if let i = folders.firstIndex(where: { $0.id == f.id }) { folders[i] = f } else { folders.append(f) }
        case let .folderRemoved(id):
            folders.removeAll { $0.id == id }
            sessions.removeAll { $0.folder == id }
        case let .sessionChanged(s):
            if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.append(s) }
        case let .sessionRemoved(id):
            sessions.removeAll { $0.id == id }
        case let .chat(session, items, reset):
            guard followed[session] != nil else { return }
            var all = reset ? [] : chats[session] ?? []
            for it in items {
                if let i = all.firstIndex(where: { $0.id == it.id }) { all[i] = it } else { all.append(it) }
            }
            chats[session] = all.sorted { $0.id < $1.id }
        case let .chatAppend(session, item, at, text):
            if followed[session] != nil { chats[session]?.add(text, to: item, at: at) }
        case let .chatInfo(session, info):
            if followed[session] != nil, chatInfo[session] != info { chatInfo[session] = info }
        case let .agents(a):
            agents = a
        case let .diffed(folder, path, _, _):
            for w in diffWaiters.removeValue(forKey: "\(folder)/\(path)") ?? [] { w.resume(returning: msg) }
        case let .limits(l, _):
            limits = Limit.ordered(l)
        case let .files(folder, branch, entries, truncated):
            guard watchedFolders[folder] != nil else { return }
            files[folder] = FolderFiles(branch: branch, changed: entries.filter { !$0.dir && $0.status != nil }, truncated: truncated)
        default: break
        }
    }

    // MARK: Reading it

    /// Folders with their live sessions, most recently active first; folders with none are left out.
    public var groups: [(folder: Folder, sessions: [Session])] {
        folders.compactMap { f in
            let s = sessions.filter { $0.folder == f.id && !$0.archived }.sorted { $0.active > $1.active }
            return s.isEmpty ? nil : (f, s)
        }
    }

    public func session(_ id: String) -> Session? { sessions.first { $0.id == id } }
    public func folder(_ id: UInt32) -> Folder? { folders.first { $0.id == id } }

    /// What a chat session waits on, if it's a permission it asked for.
    public func ask(in session: String) -> (request: String, tool: String, title: String, arg: String)? {
        for it in (chats[session] ?? []).reversed() {
            if case let .ask(request, tool, title, arg, nil) = it.kind { return (request, tool, title, arg) }
        }
        return nil
    }

    /// The files a session's agent changed since the last commit (its folder must be watched).
    public func changed(by session: Session) -> [FileEntry] {
        files[session.folder]?.changed.filter { $0.by.contains(session.id) } ?? []
    }

    /// Fills the mirror without a Mac, for renders and tests.
    public func preview(folders: [Folder], sessions: [Session], chats: [String: [ChatItem]] = [:], info: [String: ChatInfo] = [:], grids: [UInt32: Shuttle.Grid] = [:], files: [UInt32: FolderFiles] = [:], limits: [Limit] = [], via: String) {
        self.chatInfo = info
        for f in files.keys { watchedFolders[f, default: 0] += 1 }
        self.files = files
        self.limits = Limit.ordered(limits)
        self.folders = folders
        self.sessions = sessions
        for s in chats.keys { followed[s, default: 0] += 1 }
        self.chats = chats
        for t in grids.keys { watched[t, default: 0] += 1 }
        self.grids = grids
        link = .online(via)
    }
}

/// What the Mac said no with, in its words.
public struct Refusal: Error, Equatable {
    public let message: String
}

extension Agent {
    /// As people call it.
    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .shell: "Terminal"
        case .acp: "Agent"
        }
    }
}

extension Session {
    /// The line under its title: "Codex · needs you", "Claude Code · working".
    public var line: String {
        let state = switch self.state {
        case .needsYou: "needs you"
        case .working: "working"
        case .idle: "ready to review"
        case .starting: "starting"
        case .ended: "ended"
        }
        return "\(agent.name) · \(state)"
    }
}

/// A folder's branch and what's changed in it since the last commit.
public struct FolderFiles: Equatable, Sendable {
    public var branch: String?
    /// Changed files only (not folders), as the Mac lists them.
    public var changed: [FileEntry]
    /// The Mac's list stopped short: there may be more.
    public var truncated: Bool

    public init(branch: String?, changed: [FileEntry], truncated: Bool) {
        self.branch = branch
        self.changed = changed
        self.truncated = truncated
    }
}
