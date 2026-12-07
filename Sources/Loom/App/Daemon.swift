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

/// The app's one connection to loomd, shared by every terminal view.
@MainActor
final class Daemon {
    static let shared = Daemon()

    enum Event { case draw(Grid, appliedAt: CFTimeInterval), exited, disconnected }
    typealias Handler = (Event) -> Void

    /// Where this build's daemon lives. Debug and the bench get their own, so they never touch your real sessions.
    nonisolated static let socket: String = {
        let support = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Loom")
        if Bench.latencyRequested { return FileManager.default.temporaryDirectory.appending(path: "loom-bench-\(getpid())/loomd.sock").path }
        #if DEBUG
        return support.appending(path: "loomd-dev.sock").path
        #else
        return support.appending(path: "loomd.sock").path
        #endif
    }()

    private var connecting: Task<DaemonConnection, any Error>?
    private var conn: DaemonConnection?
    private var terminals: [UInt32: Handler] = [:]
    nonisolated private let screens = Screens()
    /// Open and Attach each get exactly one reply, in request order.
    private var pending: [(attach: UInt32?, handler: Handler, reply: CheckedContinuation<UInt32?, Never>)] = []

    var daemonPID: Int32? { conn?.daemonPID }

    /// Opens a terminal; `handler` is registered before any of its events are delivered.
    func open(program: String? = nil, cwd: String?, cols: UInt16, rows: UInt16, handler: @escaping Handler) async -> UInt32? {
        await request(.open(program: program, cwd: cwd, cols: cols, rows: rows), attach: nil, handler: handler)
    }

    /// Re-attaches to a terminal that outlived the last launch. False if the daemon no longer has it.
    func attach(_ id: UInt32, handler: @escaping Handler) async -> Bool {
        terminals[id] = handler
        return await request(.attach(id: id), attach: id, handler: handler) != nil
    }

    func input(_ bytes: Data, to id: UInt32) { conn?.input(bytes, to: id) }
    func resize(_ id: UInt32, cols: UInt16, rows: UInt16) { conn?.send(.resize(id: id, cols: cols, rows: rows)) }

    private func request(_ msg: ClientMsg, attach: UInt32?, handler: @escaping Handler) async -> UInt32? {
        guard let conn = await connection() else { return nil }
        return await withCheckedContinuation { reply in
            pending.append((attach, handler, reply))
            conn.send(msg)
        }
    }

    private func connection() async -> DaemonConnection? {
        if let conn { return conn }
        if connecting == nil { connecting = Task.detached { try Self.connect() } }
        do {
            let c = try await connecting!.value
            if conn !== c {
                conn = c
                let screens = screens
                c.start(onFrame: { f in
                    if f.kind == Wire.Kind.screen.rawValue {
                        guard screens.get(f.channel).apply(f.payload) else { return }
                        DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.draw(f.channel) } }
                    } else {
                        DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.control(f) } }
                    }
                }, onClose: { DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.closed() } } })
            }
            return c
        } catch {
            connecting = nil
            FileHandle.standardError.write(Data("Loom: cannot reach loomd: \(error)\n".utf8))
            return nil
        }
    }

    /// Always takes the grid (clearing its queued flag), even if no view is listening yet, so draws can't stall.
    private func draw(_ id: UInt32) {
        let screen = screens.get(id)
        let grid = screen.take()
        terminals[id]?(.draw(grid, appliedAt: screen.appliedAt))
    }

    private func control(_ f: Wire.Frame) {
        guard f.kind == Wire.Kind.control.rawValue, let msg = DaemonMsg(json: f.payload) else { return }
        switch msg {
        case let .opened(id):
            guard !pending.isEmpty else { return }
            let p = pending.removeFirst()
            terminals[id] = p.handler
            p.reply.resume(returning: id)
            draw(id)  // a first frame that beat this reply
        case let .attached(id):
            guard !pending.isEmpty else { return }
            pending.removeFirst().reply.resume(returning: id)
            draw(id)
        case let .error(message):
            FileHandle.standardError.write(Data("loomd: \(message)\n".utf8))
            guard !pending.isEmpty else { return }
            let p = pending.removeFirst()
            if let id = p.attach { terminals[id] = nil }
            p.reply.resume(returning: nil)
        case let .exited(id):
            screens.remove(id)
            terminals.removeValue(forKey: id)?(.exited)
        case .hello: break
        }
    }

    /// The daemon went away. Terminals may still be alive in a restarted daemon, so views reattach rather than close.
    private func closed() {
        conn = nil
        connecting = nil
        pending.forEach { $0.reply.resume(returning: nil) }
        pending = []
        let gone = terminals
        terminals = [:]
        gone.values.forEach { $0(.disconnected) }
    }

    nonisolated private static func connect() throws -> DaemonConnection {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/loomd")
        #if DEBUG
        // Replace a dev daemon older than the loomd just built, so Rust changes take effect.
        if let old = try? DaemonConnection(socket: socket), isStale(pid: old.daemonPID, helper: helper) {
            DaemonLauncher.stop(pid: old.daemonPID)
        }
        #endif
        return try DaemonLauncher.connect(socket: socket, helper: helper)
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
