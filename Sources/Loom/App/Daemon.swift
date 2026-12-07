import Darwin
import Foundation
import Shuttle

/// The app's one connection to loomd, shared by every terminal view. Frames arrive on Shuttle's read thread
/// and are handed to the main thread, in order, where the views live.
@MainActor
final class Daemon {
    static let shared = Daemon()

    enum Event { case screen(Data), exited }
    typealias Handler = (Event) -> Void

    private var connecting: Task<DaemonConnection, any Error>?
    private var conn: DaemonConnection?
    private var terminals: [UInt32: Handler] = [:]
    /// Open and Attach each get exactly one reply, in request order.
    private var pending: [(attach: UInt32?, handler: Handler, reply: CheckedContinuation<UInt32?, Never>)] = []

    /// Opens a terminal; `handler` is registered before any of its frames are delivered.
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
                c.start(onFrame: { f in DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.deliver(f) } } },
                        onClose: { DispatchQueue.main.async { MainActor.assumeIsolated { Daemon.shared.closed() } } })
            }
            return c
        } catch {
            connecting = nil
            FileHandle.standardError.write(Data("Loom: cannot reach loomd: \(error)\n".utf8))
            return nil
        }
    }

    private func deliver(_ f: Wire.Frame) {
        if f.kind == Wire.Kind.screen.rawValue { terminals[f.channel]?(.screen(f.payload)); return }
        guard f.kind == Wire.Kind.control.rawValue, let msg = DaemonMsg(json: f.payload) else { return }
        switch msg {
        case let .opened(id):
            guard !pending.isEmpty else { return }
            let p = pending.removeFirst()
            terminals[id] = p.handler
            p.reply.resume(returning: id)
        case let .attached(id):
            guard !pending.isEmpty else { return }
            pending.removeFirst().reply.resume(returning: id)
        case let .error(message):
            FileHandle.standardError.write(Data("loomd: \(message)\n".utf8))
            guard !pending.isEmpty else { return }
            let p = pending.removeFirst()
            if let id = p.attach { terminals[id] = nil }
            p.reply.resume(returning: nil)
        case let .exited(id):
            terminals.removeValue(forKey: id)?(.exited)
        case .hello: break
        }
    }

    private func closed() {
        conn = nil
        connecting = nil
        pending.forEach { $0.reply.resume(returning: nil) }
        pending = []
        let gone = terminals
        terminals = [:]
        gone.values.forEach { $0(.exited) }
    }

    nonisolated private static func connect() throws -> DaemonConnection {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/loomd")
        #if DEBUG
        // Dev builds use their own daemon, replaced whenever loomd was rebuilt since it started, so Rust changes take effect.
        let socket = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Loom/loomd-dev.sock").path
        if let old = try? DaemonConnection(socket: socket), isStale(pid: old.daemonPID, helper: helper) {
            kill(old.daemonPID, SIGTERM)
            for _ in 0..<100 where kill(old.daemonPID, 0) == 0 { usleep(20_000) }
        }
        #else
        let socket = DaemonLauncher.defaultSocket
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
