// SPDX-License-Identifier: Apache-2.0
import AppKit
import Darwin
import Foundation
import Shuttle

/// A terminal's grid. Screen frames patch it on Shuttle's read thread as they arrive; the view draws its latest
/// state on the main thread, at most one draw queued at a time, so a flood never backs up the main queue.
final class Screen: @unchecked Sendable {
    private let lock = NSLock()
    private var grid = Grid()
    private var drawQueued = false
    private(set) var appliedAt: CFTimeInterval = 0

    /// True when the caller should queue a draw.
    func apply(_ payload: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard grid.apply(payload) else { return false }
        appliedAt = CACurrentMediaTime()
        defer { drawQueued = true }
        return !drawQueued
    }

    func take() -> Grid {
        lock.lock(); defer { lock.unlock() }
        drawQueued = false
        return grid
    }
}

/// The app's one connection to nightd, shared by every view: requests, terminal screens, and a live copy of the
/// daemon's folders and sessions (the daemon is the source of truth; this mirrors it).
@MainActor @Observable
final class Daemon {
    static let shared = Daemon()

    enum Event { case draw(Grid, appliedAt: CFTimeInterval), exited, disconnected }
    typealias Handler = (Event) -> Void

    /// Where Nightkite keeps its daemon and looks for other editors' records: your home, or `NIGHTKITE_HOME` (a stand-in
    /// home, for demos and recordings that mustn't show your own folders).
    nonisolated static let home: URL = ProcessInfo.processInfo.environment["NIGHTKITE_HOME"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? FileManager.default.homeDirectoryForCurrentUser

    /// A path with Nightkite's home (above) as `~`.
    nonisolated static func tilde(_ path: String) -> String {
        let h = home.path
        return path == h ? "~" : path.hasPrefix(h + "/") ? "~" + path.dropFirst(h.count) : path
    }

    /// Where this build's daemon lives. Debug and the bench get their own, so they never touch your real sessions.
    nonisolated static let socket: String = {
        let support = home.appending(path: "Library/Application Support/Nightkite")
        if Bench.latencyRequested { return FileManager.default.temporaryDirectory.appending(path: "nightkite-bench-\(getpid())/nightd.sock").path }
        #if DEBUG
        let path = support.appending(path: "nightd-dev.sock").path
        #else
        let path = support.appending(path: "nightd.sock").path
        #endif
        // A Unix socket's path is at most 103 bytes; a deep NIGHTKITE_HOME passes that and the daemon can't be reached.
        if path.utf8.count > 103 { print("Nightkite: NIGHTKITE_HOME is too long for the daemon's socket (\(path.utf8.count) bytes, max 103): \(path)") }
        return path
    }()

    private(set) var folders: [Folder] = []
    private(set) var sessions: [Session] = []
    var connected: Bool { pid != nil }
    /// Counts connections, so views know to reattach after a reconnect.
    private(set) var connection = 0
    /// The first `state` has arrived: folders and sessions are real, not just empty.
    private(set) var loaded = false
    /// Files of the folders someone is looking at (`watch`), kept current by the daemon.
    private(set) var files: [UInt32: FolderFiles] = [:]
    @ObservationIgnored private var watched: [UInt32: Int] = [:]
    /// Conversations of the chat sessions someone is looking at (`follow`), by session id, in item order.
    private(set) var chats: [String: [ChatItem]] = [:]
    /// What each followed chat's agent offers (models, effort, modes, commands) and how full its context is.
    private(set) var chatInfo: [String: ChatInfo] = [:]
    @ObservationIgnored private var followed: [String: Int] = [:]
    /// Terminals' last lines, for the overview's tiles (`peek`).
    private(set) var peeks: [UInt32: [String]] = [:]

    /// Asks for a terminal's text; it arrives in `peeks`.
    func peek(_ terminal: UInt32) { conn?.send(.peek(id: terminal)) }

    /// Days before a quiet session that isn't running is archived; 0: never. The daemon keeps it.
    private(set) var archiveAfter: UInt32 = 7
    /// The permission mode new Claude sessions start in; empty: Claude's own default.
    private(set) var newMode = ""
    /// Agents run from a path you chose, not the PATH.
    private(set) var agentPaths: [Agent: String] = [:]
    /// The ACP agents Nightkite can start: those it knows, then yours.
    private(set) var agents: [AcpAgent] = []
    /// The models Claude offers (empty: not known yet), and the one its default stands for.
    private(set) var models: [ChatChoice] = []
    private(set) var defaultModel = ""
    /// Claude's rate limits as it last reported them (empty: not yet).
    private(set) var limits: [Limit] = []
    /// Relay as nightd last sent it (nil: not yet).
    private(set) var relay: Relay?
    struct Relay: Equatable {
        var connect: Bool, answer: Bool
        /// The port it listens on; nil while it can't (off, or the port is taken).
        var port: UInt16?
        var devices: [RelayDevice]
        /// The digits of the device waiting for your answer, while one is.
        var pairing: String?
        /// The relay server (`token@host:port`), whether this Mac is waiting on it now, and why it last couldn't.
        var server: String?
        var reached = false
        var problem: String?
    }
    /// A device that used the pairing code, waiting for you to compare its digits.
    var pairing: Pairing?
    struct Pairing: Equatable { let name: String, digits: String }
    /// The running daemon's process id, for Settings → About.
    private(set) var pid: Int32?
    /// A session's detail when its agent's program couldn't be found (as nightd spells it).
    static let notFound = "Couldn’t find it"
    /// When a different daemon answered a reconnect: Nightkite's core restarted (or was replaced) while the app ran.
    var restarted: Date?
    /// The last daemon this app talked to; unlike `pid`, kept through a disconnect.
    @ObservationIgnored private var lastPID: Int32?

    /// What was searched for: the query, and archived sessions only (true), the rest (false) or all (nil).
    struct SearchKey: Equatable {
        var query: String
        var archived: Bool?
    }

    /// The latest search's answer, for `key`. While a newer search runs it still holds the older one's, so check `key`.
    private(set) var found: (key: SearchKey, hits: [SearchHit])?
    @ObservationIgnored private var searching: SearchKey?

    /// Searches every session; the answer arrives in `found`. An answer to an older search is dropped.
    func search(_ key: SearchKey) {
        searching = key
        conn?.send(.search(query: key.query, archived: key.archived))
    }

    /// A file in a folder, whose diff Review shows; or with a `commit`, what that did to it, which History shows
    /// (`old`: where the file was before); or with a `pull` too, what that pull request does to it at that commit.
    struct DiffKey: Equatable {
        var folder: UInt32
        var path: String
        var commit: String?
        var old: String?
        var pull: Int?
    }

    /// The diff on show, for `key`; one that isn't committed is asked for again whenever that folder's files change.
    private(set) var shownDiff: (key: DiffKey, lines: [String], truncated: Bool)?
    @ObservationIgnored private var diffing: DiffKey?
    /// One request at a time, so answers can't arrive out of order; a change meanwhile asks again after it.
    @ObservationIgnored private var diffAsked: DiffKey?
    @ObservationIgnored private var diffAgain = false

    /// Shows `key`'s diff in `shownDiff` and keeps it current; nil stops.
    func showDiff(_ key: DiffKey?) {
        guard key != diffing else { return }
        diffing = key
        shownDiff = nil
        askDiff()
    }

    /// Only if it's still that one: another view's can appear before the last one's goes.
    func hideDiff(_ key: DiffKey) {
        if diffing == key { showDiff(nil) }
    }

    private func askDiff() {
        guard let d = diffing else { return }
        if let asked = diffAsked, asked.pull == nil || asked == d { diffAgain = true; return }  // GitHub can be slow: nothing else waits for it
        diffAsked = d
        conn?.send(d.commit.map { hash in
            d.pull.map { .pullDiff(folder: d.folder, number: $0, hash: hash, path: d.path) } ?? .commitDiff(folder: d.folder, hash: hash, path: d.path, old: d.old)
        } ?? .diff(folder: d.folder, path: d.path))
    }

    /// What GitHub last said, kept so that a view opens with it at once. `problem`: why the latest look brought nothing
    /// (`value` is then from the one before); `need`: what would fix that.
    struct Heard<Value> {
        var value: Value?
        var me = ""
        /// The repository's page there.
        var github = ""
        var need: GhNeed?
        var problem: String?
        /// When it was asked last, and when it last answered.
        var asked = Date.distantPast
        var at = Date.distantPast
        var asking = false
    }

    struct PullKey: Hashable { var folder: UInt32, number: Int }

    /// Pull requests by folder, and how many are open in all.
    private(set) var pulls: [UInt32: Heard<(open: Int, list: [Pull])>] = [:]
    /// Pull requests looked at, each asked for until its files are here too.
    private(set) var pullDetails: [PullKey: Heard<PullDetail>] = [:]

    /// Asks GitHub again. Only ever for something on show: nothing asks in the background.
    func askPulls(_ folder: UInt32) {
        guard pulls[folder]?.asking != true else { return }
        pulls[folder, default: Heard()].asking = true
        pulls[folder]?.asked = .now
        conn?.send(.pulls(folder: folder))
    }

    func askPull(_ key: PullKey) {
        guard pullDetails[key]?.asking != true else { return }
        pullDetails[key, default: Heard()].asking = true
        pullDetails[key]?.asked = .now
        conn?.send(.pull(folder: key.folder, number: key.number))
    }

    /// How many of a folder's pull requests waited on your review when last looked at.
    func waiting(_ folder: UInt32) -> Int {
        pulls[folder].map { p in p.value?.list.count { $0.group(me: p.me) == .asked } ?? 0 } ?? 0
    }

    private func hear<V>(_ old: Heard<V>?, _ value: V?, me: String, github: String, need: GhNeed?, problem: String?) -> Heard<V> {
        var h = old ?? Heard()
        h.asking = false
        (h.need, h.problem) = (need, problem)
        if let value { (h.value, h.me, h.github, h.at) = (value, me, github, .now) }
        return h
    }

    /// Runs a command in a new terminal of a folder, for what you have to do yourself there (sign in, say). False if it couldn't open.
    func runInTerminal(_ command: String, folder: UInt32, title: String) async -> Bool {
        guard case let .sessionChanged(shell) = await request(.newSession(folder: folder, agent: .shell, title: title, cols: 100, rows: 30)), let t = shell.terminal else { return false }
        Workspace.shared.open(shell.id)
        input(Data((command + "\r").utf8), to: t)
        return true
    }

    /// A folder's commits, laid out. `problem`: why there are none.
    struct FolderLog {
        var folder: UInt32
        var tips: String
        var graph: CommitGraph
        var more: Bool
        /// The repository's page there.
        var github: String?
        var problem: String?
    }

    /// The commits History shows; asked for again, like the diff, as that folder's files change.
    private(set) var log: FolderLog?
    @ObservationIgnored private var logging: UInt32?
    @ObservationIgnored private var logAsked = false
    @ObservationIgnored private var logAgain = false

    /// Shows a folder's commits in `log` and keeps them current, until `hideLog`.
    func showLog(_ folder: UInt32) {
        logging = folder
        askLog()
    }

    /// Only if it's still that folder's: moving to another, its view can appear before the last one's goes.
    func hideLog(_ folder: UInt32) {
        if logging == folder { logging = nil }
    }

    private func askLog() {
        guard let f = logging else { return }
        if logAsked { logAgain = true; return }
        logAsked = true
        conn?.send(.log(folder: f, tips: log?.folder == f && log?.problem == nil ? log?.tips : nil))
    }

    struct CommitDetail {
        var folder: UInt32
        var hash: String
        var body: String
        var files: [ChangedFile]
        var truncated: Bool
        var problem: String?
    }

    /// The commit chosen in History. One never changes, so it's asked for once.
    private(set) var commit: CommitDetail?
    @ObservationIgnored private var committing: (folder: UInt32, hash: String)?

    func showCommit(_ folder: UInt32, _ hash: String) {
        committing = (folder, hash)
        if commit?.folder != folder || commit?.hash != hash || commit?.problem != nil { conn?.send(.commit(folder: folder, hash: hash)) }
    }

    struct FolderFiles {
        var branch: String?
        var tree: FileTree  // built once per listing, not per redraw
        var truncated: Bool
    }

    @ObservationIgnored private var connecting: Task<DaemonConnection, any Error>?
    @ObservationIgnored private var conn: DaemonConnection?
    @ObservationIgnored private var terminals: [UInt32: Handler] = [:]
    @ObservationIgnored nonisolated private let screens = Screens()
    @ObservationIgnored private var nextReq: UInt32 = 0
    /// Waiting requests by `req`. A handler is registered on the reply's terminal before anyone resumes.
    @ObservationIgnored private var pending: [UInt32: (handler: Handler?, reply: CheckedContinuation<DaemonMsg, Never>)] = [:]

    /// What a request came back refused with, if it was.
    func failure(_ msg: ClientMsg) async -> String? {
        if case let .error(message) = await request(msg) { message } else { nil }
    }

    /// Sends a request and waits for its reply. Without a daemon the reply is an `error`.
    /// `handler`: attach it to whatever terminal the reply names (opened, attached, or a session's).
    @discardableResult
    func request(_ msg: ClientMsg, handler: Handler? = nil) async -> DaemonMsg {
        guard let conn = await connection() else { return .error("Nightkite’s core isn’t running") }
        guard self.conn === conn else { return .error("Nightkite’s core stopped") }  // closed while we connected
        nextReq &+= 1
        let req = nextReq
        return await withCheckedContinuation { reply in
            pending[req] = (handler, reply)
            conn.send(msg.frame(req: req))
        }
    }

    /// Re-attaches a handler to a terminal another request already attached (after a reconnect, say).
    func listen(_ terminal: UInt32, handler: @escaping Handler) {
        terminals[terminal] = handler
        draw(terminal)
    }

    /// Connects (spawning nightd if needed) and subscribes, so the mirror fills.
    /// Connects, starting nightd if it isn't running. If that fails (it wouldn't start, or didn't answer), keeps trying.
    func start() async {
        if await connection() == nil { Task { await reconnect() } }
    }

    /// After losing the daemon, or failing to reach it at all: try again, backing off to every 5 s, until a connection
    /// holds. One loop at a time.
    @ObservationIgnored private var reconnecting = false
    private func reconnect() async {
        guard !reconnecting else { return }
        reconnecting = true
        defer { reconnecting = false }
        var wait = 0.5
        while !connected {
            try? await Task.sleep(for: .seconds(wait))
            _ = await connection()
            wait = min(wait * 2, 5)
        }
    }

    /// Keeps `files[folder]` current until a matching `unwatch`. Counted, so two views can watch one folder.
    func watch(_ folder: UInt32) {
        watched[folder, default: 0] += 1
        if watched[folder] == 1 { Task { await request(.watchFiles(folder: folder)) } }
    }

    func unwatch(_ folder: UInt32) {
        guard let n = watched[folder] else { return }
        if n > 1 { watched[folder] = n - 1; return }
        watched[folder] = nil
        files[folder] = nil
        conn?.send(.unwatchFiles(folder: folder))
    }

    /// Keeps `chats[session]` current until a matching `unfollow`. Counted, like `watch`.
    func follow(_ session: String) {
        followed[session, default: 0] += 1
        guard followed[session] == 1 else { return }
        // In order with a later `unfollow`'s detach; with no connection yet, connecting attaches it.
        if let conn { conn.send(ClientMsg.chatAttach(session: session).frame(req: 0)) } else { Task { await start() } }
    }

    func unfollow(_ session: String) {
        guard let n = followed[session] else { return }
        if n > 1 { followed[session] = n - 1; return }
        followed[session] = nil
        chats[session] = nil
        chatInfo[session] = nil
        conn?.send(.chatDetach(session: session))
    }

    /// Stops a terminal's screens coming to this app (it keeps running).
    func detach(_ id: UInt32) {
        terminals[id] = nil
        screens.remove(id)
        conn?.send(.detach(id: id))
    }

    func input(_ bytes: Data, to id: UInt32) { conn?.input(bytes, to: id) }
    func resize(_ id: UInt32, cols: UInt16, rows: UInt16) { conn?.send(.resize(id: id, cols: cols, rows: rows)) }
    func scroll(_ id: UInt32, lines: Int32) { conn?.send(.scroll(id: id, lines: lines)) }

    private func connection() async -> DaemonConnection? {
        if let conn { return conn }
        if connecting == nil { connecting = Task.detached { try Self.connect() } }
        do {
            let c = try await connecting!.value
            if conn !== c {
                conn = c
                if let old = lastPID, old != c.daemonPID { restarted = .now }
                pid = c.daemonPID
                lastPID = c.daemonPID
                diffAsked = nil  // a request on the old connection won't be answered
                diffAgain = false
                if diffing != nil { Task { askDiff() } }
                logAsked = false
                if logging != nil { Task { askLog() } }
                if let c = committing { Task { showCommit(c.folder, c.hash) } }
                for f in pulls.keys where pulls[f]?.asking == true { c.send(ClientMsg.pulls(folder: f).frame(req: 0)) }
                for k in pullDetails.keys where pullDetails[k]?.asking == true { c.send(ClientMsg.pull(folder: k.folder, number: k.number).frame(req: 0)) }
                connection += 1
                let screens = screens
                c.start(onFrame: { f in
                    if f.kind == Wire.Kind.screen.rawValue {
                        guard screens.get(f.channel).apply(f.payload) else { return }
                        DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.draw(f.channel) } }
                    } else if f.kind == Wire.Kind.control.rawValue, let r = Reply(json: f.payload) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.receive(r) } }
                    }
                }, onClose: { DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.closed() } } })
                c.send(ClientMsg.subscribe.frame(req: 0))  // req 0: the state snapshot, handled like an event
                for folder in watched.keys { c.send(ClientMsg.watchFiles(folder: folder).frame(req: 0)) }  // after a reconnect
                for session in followed.keys { c.send(ClientMsg.chatAttach(session: session).frame(req: 0)) }
            }
            return c
        } catch {
            connecting = nil
            FileHandle.standardError.write(Data("Nightkite: cannot reach nightd: \(error)\n".utf8))
            return nil
        }
    }

    /// Always takes the grid (clearing its queued flag), even if no view is listening yet, so draws can't stall.
    private func draw(_ id: UInt32) {
        let screen = screens.get(id)
        let grid = screen.take()
        terminals[id]?(.draw(grid, appliedAt: screen.appliedAt))
    }

    private func receive(_ r: Reply) {
        apply(r.msg)
        guard let req = r.req, let p = pending.removeValue(forKey: req) else { return }
        if let handler = p.handler, let t = Self.terminal(in: r.msg) {
            terminals[t] = handler
            draw(t)  // a first frame that beat this reply
        }
        p.reply.resume(returning: r.msg)
    }

    private static func terminal(in msg: DaemonMsg) -> UInt32? {
        switch msg {
        case let .opened(id), let .attached(id): id
        case let .sessionChanged(s): s.terminal
        default: nil
        }
    }

    /// Keeps the mirror of folders and sessions current.
    private func apply(_ msg: DaemonMsg) {
        switch msg {
        case let .state(f, s):
            // Seeded once from what's open; after that, opening a folder notes it.
            if RecentFolders.all.isEmpty { for folder in f.reversed() { RecentFolders.note(folder.path) } }
            folders = f
            sessions = s
            loaded = true
            prunePeeks()
        case let .folderChanged(f):
            RecentFolders.note(f.path)
            if let i = folders.firstIndex(where: { $0.id == f.id }) { folders[i] = f } else { folders.append(f) }
        case let .folderRemoved(id):
            folders.removeAll { $0.id == id }
            files[id] = nil
            watched[id] = nil
            pulls[id] = nil
            pullDetails = pullDetails.filter { $0.key.folder != id }
        case let .files(folder, branch, entries, truncated):
            // Many listings say what the last did: those sort and redraw nothing. The diff is asked for either way, as a
            // file edited again lists the same.
            if let old = files[folder], old.branch == branch, old.truncated == truncated, old.tree.entries == entries {} else if watched[folder] != nil {
                files[folder] = FolderFiles(branch: branch, tree: FileTree(entries), truncated: truncated)
            }
            if diffing?.folder == folder, diffing?.commit == nil { askDiff() }
            if logging == folder { askLog() }
        case let .diffed(folder, path, lines, truncated, commit):
            let wanted = diffing.flatMap { $0.folder == folder && $0.path == path && $0.commit == commit ? $0 : nil }
            if diffAsked.map({ $0.folder == folder && $0.path == path && $0.commit == commit }) == true { diffAsked = nil }
            if let wanted { shownDiff = (wanted, lines, truncated) }
            // A newer change, or the file chosen since: ask (again) now that nothing is in flight.
            if diffAsked == nil, diffAgain || (diffing != nil && wanted == nil) { diffAgain = false; askDiff() }
        case let .logged(folder, tips, commits, more, github, problem):
            logAsked = false
            if folder == logging, let commits { log = FolderLog(folder: folder, tips: tips, graph: CommitGraph(commits), more: more, github: github, problem: problem) }
            if logAgain || (logging != nil && folder != logging) { logAgain = false; askLog() }
        case let .committed(folder, hash, body, files, truncated, problem):
            if let c = committing, c == (folder, hash) { commit = CommitDetail(folder: folder, hash: hash, body: body, files: files, truncated: truncated, problem: problem) }
        case let .pullList(folder, me, github, open, list, need, problem):
            guard folders.contains(where: { $0.id == folder }) else { return }
            pulls[folder] = hear(pulls[folder], problem == nil ? (open, list) : nil, me: me, github: github, need: need, problem: problem)
        case .pullRead(let folder, let number, let me, let github, var pull, let need, let problem):
            guard folders.contains(where: { $0.id == folder }) else { return }
            let key = PullKey(folder: folder, number: number), old = pullDetails[key]
            if pull?.hash == old?.value?.hash { pull?.files = old?.value?.files }  // the same commit's: they stay while they're read again
            var h = hear(old, pull, me: me, github: github, need: need, problem: problem)
            h.asking = pull != nil
            pullDetails[key] = h
        case let .pullFiles(folder, number, hash, files):
            let key = PullKey(folder: folder, number: number)
            guard var h = pullDetails[key], h.value?.hash == hash else { return }
            h.asking = false
            h.value?.files = files
            pullDetails[key] = h
        case let .sessionChanged(s):
            let old = sessions.first { $0.id == s.id }?.state
            if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.append(s) }
            Notifier.shared.changed(s, from: old)
            prunePeeks()
        case let .sessionRemoved(id):
            sessions.removeAll { $0.id == id }
            chats[id] = nil
            prunePeeks()
        case let .peek(id, lines):
            // A reply that outlived its terminal is dropped.
            if peeks[id] != lines, sessions.contains(where: { $0.terminal == id }) { peeks[id] = lines }
        case let .prefs(days, paths, mode):
            archiveAfter = days
            agentPaths = paths
            newMode = mode
        case let .agents(a):
            if agents != a { agents = a }
        case let .models(m, model):
            if models != m { models = m }
            if defaultModel != model { defaultModel = model }
        case let .limits(l, _):
            if limits != l { limits = l }
        case let .relay(connect, answer, port, devices, waiting, server, reached, problem):
            relay = Relay(connect: connect, answer: answer, port: port, devices: devices, pairing: waiting,
                          server: server, reached: reached, problem: problem)
            // Answered, refused, timed out, or the device gave up: nightd no longer waits on it.
            if pairing?.digits != waiting { pairing = nil }
        case let .relayPairing(name, digits):
            // Only while nightd still waits on it (its status, sent first, names it).
            if relay?.pairing == digits { pairing = Pairing(name: name, digits: digits) }
        case let .found(query, archived, hits):
            let key = SearchKey(query: query, archived: archived)
            if key == searching { found = (key, hits) }
        case let .chat(session, items, reset):
            guard followed[session] != nil else { return }
            var list = reset ? [] : chats[session] ?? []
            for item in items {
                // Changed items are recent, so look from the end; new ones come in id order.
                if let i = list.lastIndex(where: { $0.id == item.id }) { list[i] = item } else { list.append(item) }
            }
            chats[session] = list
        case let .chatAppend(session, item, at, text):
            if followed[session] != nil { chats[session]?.add(text, to: item, at: at) }
        case let .chatInfo(session, info):
            if followed[session] != nil, chatInfo[session] != info { chatInfo[session] = info }
        case let .exited(id):
            peeks[id] = nil
            screens.remove(id)
            terminals.removeValue(forKey: id)?(.exited)
        case let .error(message):
            FileHandle.standardError.write(Data("nightd: \(message)\n".utf8))
        default: break
        }
    }

    /// A glance is kept only while a session still runs that terminal (the overview never attaches, so it misses `exited`).
    private func prunePeeks() {
        let live = Set(sessions.compactMap(\.terminal))
        peeks = peeks.filter { live.contains($0.key) }
    }

    /// The daemon went away. Terminals may still be alive in a restarted daemon, so views reattach rather than close.
    private func closed() {
        peeks = [:]
        relay = nil  // a restarted daemon sends its own; a pairing it had is gone
        pairing = nil
        conn = nil
        pid = nil
        connecting = nil
        pending.values.forEach { $0.reply.resume(returning: .error("Nightkite’s core stopped")) }
        pending = [:]
        let gone = terminals
        terminals = [:]
        gone.values.forEach { $0(.disconnected) }
        Task { await reconnect() }
    }

    nonisolated private static func connect() throws -> DaemonConnection {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/nightd")
        #if DEBUG
        // Replace a dev daemon older than the nightd just built, so Rust changes take effect.
        return try DaemonLauncher.connect(socket: socket, helper: helper) { isStale(pid: $0, helper: helper) }
        #else
        return try DaemonLauncher.connect(socket: socket, helper: helper)
        #endif
    }

    nonisolated private static func isStale(pid: Int32, helper: URL) -> Bool {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0,
              let built = try? helper.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return false }
        return built.timeIntervalSince1970 > TimeInterval(info.pbi_start_tvsec)
    }
}

/// Channel → Screen, shared by the read thread and the main thread.
private final class Screens: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [UInt32: Screen] = [:]

    func get(_ id: UInt32) -> Screen {
        lock.lock(); defer { lock.unlock() }
        if let s = map[id] { return s }
        let s = Screen()
        map[id] = s
        return s
    }

    func remove(_ id: UInt32) { lock.lock(); map[id] = nil; lock.unlock() }
}
