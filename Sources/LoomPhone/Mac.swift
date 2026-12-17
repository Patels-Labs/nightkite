import Foundation
import Phone
import Security
import Shuttle
#if canImport(UIKit)
import UIKit
#endif

/// This iPhone's one paired Mac: its key in the Keychain, how to reach it, and pairing.
@MainActor @Observable
final class Paired {
    /// The Mac's pairing link without its one-time secret: its key, addresses, relay and name.
    private(set) var link: String?
    private(set) var remote: Remote?

    var pairing: PairStep = .scan
    var failure: String?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    /// Counts pairings, so one you cancelled can't finish later.
    @ObservationIgnored private var attempt = 0

    init() {
        link = Keychain.get("mac").flatMap { String(data: $0, encoding: .utf8) }
        if let link { remote = Self.remote(link) }
    }

    /// This device's private key, made on first use and kept in the Keychain (this device only).
    nonisolated static var key: [UInt8] {
        if let k = Keychain.get("device-key"), k.count == 32 { return [UInt8](k) }
        var k = [UInt8](repeating: 0, count: 32)
        loom_new_key(&k)
        Keychain.set("device-key", Data(k))
        return k
    }

    static func name(in link: String) -> String {
        URLComponents(string: link)?.queryItems?.first { $0.name == "name" }?.value ?? "Your Mac"
    }

    private static func remote(_ link: String) -> Remote {
        Remote(macName: name(in: link)) {
            try await Task.detached { try Link.connect(link) }.value
        }
    }

    /// Pairs with the Mac a scanned or pasted `loom://pair` link names.
    func pair(_ url: String) {
        guard waiting == nil else { return }
        guard url.hasPrefix("loom://pair?") else { failure = "That isn’t a Loom pairing code."; return }
        failure = nil
        pairing = .reaching
        attempt += 1
        let mine = attempt
        waiting = Task {
            defer { if mine == attempt { waiting = nil } }
            do {
                let handshake = try await Task.detached { try Link.dial(url, pair: true) }.value
                guard mine == attempt else { loom_link_free(handshake.link); return }
                pairing = .compare(digits: handshake.digits)
                let fd = try await Task.detached { try Link.verdict(handshake.link) }.value
                close(fd)  // the link it gave is dropped; Agents connects as a paired device
                guard mine == attempt else { return }
                let kept = Self.withoutSecret(url)
                Keychain.set("mac", Data(kept.utf8))
                link = kept
                pairing = .paired(mac: Self.name(in: kept), via: handshake.via)
            } catch {
                guard mine == attempt else { return }
                pairing = .scan
                failure = (error as? Link.Failure)?.message ?? error.localizedDescription
            }
        }
    }

    /// Gives up on a pairing: the screen goes back to the camera at once. (The Mac's prompt goes when it times out
    /// or you refuse there; a late yes is ignored here.)
    func cancelPairing() {
        attempt += 1
        waiting = nil
        pairing = .scan
    }

    /// Shows the Agents of the Mac just paired.
    func finish() {
        guard let link else { return }
        remote = Self.remote(link)
        pairing = .scan
    }

    /// Forgets the Mac, to pair again (or with another).
    func forget() {
        remote?.stop()
        remote = nil
        link = nil
        Keychain.delete("mac")
        pairing = .scan
    }

    static func withoutSecret(_ url: String) -> String {
        guard var c = URLComponents(string: url) else { return url }
        c.queryItems = c.queryItems?.filter { $0.name != "secret" }
        return c.string ?? url
    }
}

/// The C functions, made Swift: each blocks, so call them off the main thread.
enum Link {
    struct Failure: Error { let message: String }
    struct Handshake: @unchecked Sendable {
        let link: OpaquePointer
        let digits: String
        let via: String
    }

    static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func dial(_ url: String, pair: Bool) throws -> Handshake {
        var out = LoomResult()
        let key = Paired.key
        let device = deviceName
        guard let link = loom_dial(url, key, device, pair, &out) else { throw Failure(message: text(out.error)) }
        return Handshake(link: link, digits: text(out.digits), via: text(out.via))
    }

    /// Let in: the socket carrying the frame protocol.
    static func verdict(_ link: OpaquePointer) throws -> Int32 {
        var out = LoomResult()
        let fd = loom_verdict(link, &out)
        guard fd >= 0 else { throw Failure(message: text(out.error)) }
        return fd
    }

    /// Reaches the paired Mac as a known device; its connection has said hello.
    static func connect(_ url: String) throws -> (DaemonConnection, String) {
        let h = try dial(url, pair: false)
        let fd = try verdict(h.link)
        return (try DaemonConnection(fd: fd), h.via)
    }

    /// What the Mac shows while pairing.
    static var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return "iPhone"
        #endif
    }
}


/// The device key and the paired Mac, in the Keychain: this device only, readable after its first unlock (so
/// the app can reconnect in the background).
enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.heetpatel.loom.phone", kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static func set(_ account: String, _ data: Data) {
        delete(account)
        var q = query(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
