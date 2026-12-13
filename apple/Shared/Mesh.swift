import Foundation
import CFipsVNC

/// The app's own FIPS node (in-process, no system VPN) and its forwarder.
enum Mesh {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func take(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { fipsvnc_free_string(p) }
        return String(cString: p)
    }

    private static let lock = NSLock()
    private static var cachedKey: String?

    /// Throws when the Keychain can't be read; nothing is cached then, so
    /// the next try reads again (after unlock, or once access is allowed).
    static func nsec() throws -> String {
        lock.lock(); defer { lock.unlock() }
        if let k = cachedKey { return k }
        let k = try KeyStore.meshKey { take(fipsvnc_generate_nsec()) ?? "" }
        cachedKey = k
        return k
    }

    /// This device's npub, or "" when its key can't be read.
    static var npub: String { (try? nsec()).flatMap { take(fipsvnc_npub($0)) } ?? "" }

    /// `npub`'s mesh address, or nil for a bad npub.
    static func address(of npub: String) -> String? {
        take(fipsvnc_address(clean(npub)))
    }

    static func clean(_ npub: String) -> String {
        var n = npub.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        if n.hasSuffix(".fips") { n.removeLast(5) }
        return n
    }

    /// Blocks up to ~30 s.
    static func start() throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = fipsvnc_start(try nsec(), nil, &err)
        let msg = take(err)
        if rc == 0 || rc == -2 { return }
        throw Failure(message: msg ?? "This device's node would not start (\(rc)).")
    }

    static func status() -> [String: Any] {
        let s = take(fipsvnc_status_json()) ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    static func waitForPeer(timeout: TimeInterval = 30) throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if (status()["peers"] as? Int ?? 0) > 0 { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Failure(message: "Can't reach the mesh yet. Check the network and try again.")
    }

    /// A 127.0.0.1 port that reaches `npub`'s port over the mesh.
    static func forward(npub: String, port: UInt16 = 5900) throws -> UInt16 {
        var err: UnsafeMutablePointer<CChar>?
        let rc = fipsvnc_forward(clean(npub), port, &err)
        let msg = take(err)
        guard rc > 0 else { throw Failure(message: msg ?? "Could not dial that Mac (\(rc)).") }
        return UInt16(rc)
    }

    /// Close a forward and its connection (on disconnect).
    static func unforward(_ local: UInt16) {
        fipsvnc_unforward(local)
    }
}
