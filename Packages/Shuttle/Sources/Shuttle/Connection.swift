// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

public enum ShuttleError: Error, CustomStringConvertible {
    case system(String, Int32)
    case daemon(String)
    case closed
    /// The daemon speaks another protocol version; `pid` lets the caller replace it.
    case versionMismatch(version: UInt32, pid: Int32)

    public var description: String {
        switch self {
        case let .system(what, err): "\(what): \(String(cString: strerror(err)))"
        case let .daemon(msg): "loomd: \(msg)"
        case .closed: "loomd closed the connection"
        case let .versionMismatch(v, pid): "loomd \(pid) speaks protocol \(v), this app \(Wire.protocolVersion)"
        }
    }
}

/// A connection to loomd over its Unix socket. Reads on a dedicated thread (lowest latency for screen frames);
/// writes are serialised by a lock and may come from any thread.
public final class DaemonConnection: @unchecked Sendable {
    public let daemonPID: Int32
    private let fd: Int32
    private let writeLock = NSLock()
    private let leftover: Data

    /// Connects and does the Hello handshake. Throws if nothing is listening or the protocol differs.
    public convenience init(socket path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ShuttleError.system("socket", errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) // a dead daemon must not kill the app
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(fd); throw ShuttleError.system("socket path too long", ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in dst.copyBytes(from: bytes) }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { let e = errno; Darwin.close(fd); throw ShuttleError.system("connect \(path)", e) }

        // The kernel's word for who is listening, not the daemon's: used to stop it, so it must not be spoofable.
        var pid: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len)
        try self.init(fd: fd, pid: pid)
    }

    /// Takes an open socket that speaks the frame protocol (a Relay device's link, say) and does the Hello
    /// handshake on it. It owns `fd` from here, and closes it if the handshake fails.
    public init(fd: Int32, pid: Int32 = 0) throws {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        // Something that isn't loomd (or a wedged one) must not hang the caller: bound the handshake.
        var timeout = timeval(tv_sec: 2, tv_usec: 0), none = timeval()
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        do {
            try Self.write(fd, ClientMsg.hello.frame)
            while true {
                let frame = try Self.readFrame(fd, &buffer)
                guard frame.kind == Wire.Kind.control.rawValue, let msg = DaemonMsg(json: frame.payload) else { continue }
                if case let .hello(version, _) = msg {
                    guard version == Wire.protocolVersion else { throw ShuttleError.versionMismatch(version: version, pid: pid) }
                    break
                }
                // Protocol 1 daemons refused a newer hello with an error instead of their own hello.
                if case let .error(m) = msg { throw m.hasPrefix("expected hello") ? ShuttleError.versionMismatch(version: 1, pid: pid) : .daemon(m) }
            }
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.fd = fd
        daemonPID = pid
        leftover = buffer
    }

    /// Starts delivering frames on a background thread. `onClose` runs once when the socket ends.
    public func start(onFrame: @escaping @Sendable (Wire.Frame) -> Void, onClose: @escaping @Sendable () -> Void) {
        let fd = fd, leftover = leftover
        let thread = Thread {
            var buffer = leftover
            while let frame = try? Self.readFrame(fd, &buffer) { onFrame(frame) }
            onClose()
        }
        thread.name = "Shuttle.read"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func send(_ msg: ClientMsg) { send(msg.frame) }

    /// Input in chunks well under the frame limit, so a huge paste can't get the connection dropped.
    public func input(_ bytes: Data, to id: UInt32) {
        var at = bytes.startIndex
        while at < bytes.endIndex {
            let end = bytes.index(at, offsetBy: 64 * 1024, limitedBy: bytes.endIndex) ?? bytes.endIndex
            send(Wire.frame(.input, channel: id, bytes[at..<end]))
            at = end
        }
    }

    public func send(_ data: Data) {
        writeLock.lock(); defer { writeLock.unlock() }
        try? Self.write(fd, data)
    }

    public func close() { shutdown(fd, SHUT_RDWR) }

    deinit { Darwin.close(fd) }

    private static func write(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; throw ShuttleError.system("write", errno) }
                off += n
            }
        }
    }

    private static func readFrame(_ fd: Int32, _ buffer: inout Data) throws -> Wire.Frame {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64 * 1024) { chunk in
            try readFrame(fd, &buffer, chunk)
        }
    }

    private static func readFrame(_ fd: Int32, _ buffer: inout Data, _ chunk: UnsafeMutableBufferPointer<UInt8>) throws -> Wire.Frame {
        while true {
            do { if let f = try Wire.takeFrame(&buffer) { return f } } catch { throw ShuttleError.daemon("oversized frame") }
            let n = Darwin.read(fd, chunk.baseAddress, chunk.count)
            if n < 0 { if errno == EINTR { continue }; throw ShuttleError.system("read", errno) }
            if n == 0 { throw ShuttleError.closed }
            buffer.append(chunk.baseAddress!, count: n)
        }
    }
}

#if os(macOS)
/// Finds or starts the daemon. The daemon outlives the app; the app is just a client.
public enum DaemonLauncher {
    public static var defaultSocket: String {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Nightkite/loomd.sock").path
    }

    /// Connects to a running daemon, or spawns `helper` detached (its own session) and waits for it.
    /// A daemon speaking another protocol, or one `replace` picks (a stale build), is replaced by a new one that takes
    /// over its terminals (`--takeover`), so updating doesn't end anyone's agents.
    public static func connect(socket: String, helper: URL, timeout: TimeInterval = 5,
                               replace: (Int32) -> Bool = { _ in false }) throws -> DaemonConnection {
        var old: Int32 = 0
        do {
            let c = try DaemonConnection(socket: socket)
            guard replace(c.daemonPID) else { return c }
            old = c.daemonPID
            c.close()
        } catch let ShuttleError.versionMismatch(_, pid) {
            old = pid
        } catch {}
        try spawn(helper: helper, socket: socket, takeover: old != 0)
        // A handover can take a while (each terminal parks, the old daemon waits for the ack).
        let deadline = Date().addingTimeInterval(old != 0 ? max(timeout, 20) : timeout)
        while true {
            do {
                let c = try DaemonConnection(socket: socket)
                if c.daemonPID != old { return c }
                c.close()  // still the old one, mid-handover
            } catch {
                if Date() > deadline { throw error }
            }
            if Date() > deadline { throw ShuttleError.daemon("the old daemon didn't hand over") }
            usleep(20_000)
        }
    }

    /// SIGTERM, then waits up to 2 s for the process to be gone (it releases the socket's lock as it exits).
    public static func stop(pid: Int32) {
        guard pid > 0 else { return }
        kill(pid, SIGTERM)
        for _ in 0..<100 where kill(pid, 0) == 0 { usleep(20_000) }
    }

    /// `posix_spawn` with `POSIX_SPAWN_SETSID`, stdio to /dev/null and stderr to ~/Library/Logs/Nightkite/loomd.log.
    public static func spawn(helper: URL, socket: String, takeover: Bool = false) throws {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Nightkite")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, logs.appending(path: "loomd.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
        // Own session; default signal handling and an empty mask whatever ours are; no inherited fds but 0–2.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var all = sigset_t(), empty = sigset_t()
        sigfillset(&all); sigemptyset(&empty)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &empty)
        let args = ([helper.path, "--socket", socket] + (takeover ? ["--takeover"] : [])).map { strdup($0) } + [nil]
        defer { args.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, helper.path, &actions, &attr, args, environ)
        guard rc == 0 else { throw ShuttleError.system("spawn \(helper.path)", rc) }
        // It's our child until we exit: reap it if it dies first, so `kill(pid, 0)` doesn't see a zombie.
        Thread.detachNewThread { var status: Int32 = 0; waitpid(pid, &status, 0) }
    }
}
#endif
