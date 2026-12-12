import Foundation
import CFipsVNC

/// The app's own FIPS node (in-process, no system VPN) and its forwarder.
/// The key is a mesh key only, never a Nostr account key.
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

    /// MVP: the key lives in Application Support (Keychain is step 7).
    static var keyURL: URL {
        if let path = ProcessInfo.processInfo.environment["FIPSVNC_KEY"] { return URL(fileURLWithPath: path) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FipsVNC", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mesh.nsec")
    }

    static func nsec() -> String {
        if let k = try? String(contentsOf: keyURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
            return k
        }
        let k = take(fipsvnc_generate_nsec()) ?? ""
        try? k.write(to: keyURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        return k
    }

    static var npub: String { take(fipsvnc_npub(nsec())) ?? "" }

    /// Blocks up to ~30 s.
    static func start() throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = fipsvnc_start(nsec(), nil, &err)
        let msg = take(err)
        if rc == 0 || rc == -2 { return }
        throw Failure(message: msg ?? "the mesh would not start (\(rc))")
    }

    static func status() -> [String: Any] {
        let s = take(fipsvnc_status_json()) ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    /// Wait until the node has a peer (the mesh is reachable).
    static func waitForPeer(timeout: TimeInterval = 30) throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if (status()["peers"] as? Int ?? 0) > 0 { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Failure(message: "No mesh peer yet. Check the network and try again.")
    }

    /// 127.0.0.1 port that reaches `npub`'s port over the mesh.
    static func forward(npub: String, port: UInt16 = 5900) throws -> UInt16 {
        var err: UnsafeMutablePointer<CChar>?
        let rc = fipsvnc_forward(npub.trimmingCharacters(in: .whitespacesAndNewlines), port, &err)
        let msg = take(err)
        guard rc > 0 else { throw Failure(message: msg ?? "could not dial (\(rc))") }
        return UInt16(rc)
    }
}
