import CryptoKit
import Foundation
import secp256k1

/// Is it FIPS Node that answers on 127.0.0.1:4240? Any app on the device can
/// answer there while FIPS Node is off. Bridge v2 `hello` (fips-apple
/// docs/BRIDGE_CONTRACT.md) has the node sign a fresh number with its key.
/// Once, the user copies the npub in FIPS Node and pastes it here (`NodePin`).
///
/// `stream` answers aren't signed, so one hello isn't enough: `Session` asks
/// before the route is opened and again just before the login leaves, and wants
/// the same key and the same `run` (new each time the node starts) both times.
/// Then the same node held the port all along.
enum NodeProof {
    struct Hello: Equatable {
        /// The node's npub, proven by its signature.
        let node: String
        /// The node's current run. The node says it; it isn't signed.
        let run: String
    }

    /// One question: a fresh number, and a throwaway key it's bound to. The
    /// key needs no secret, because nothing ever signs with it.
    struct Question {
        let nc: Data, app: Data
        static func fresh() -> Question {
            var x: Data
            repeat { x = random(32) } while point(x) == nil
            return Question(nc: random(16), app: x)
        }
        var request: Data {
            Data(#"{"v":2,"op":"hello","api":1,"app":"\#(MeshName.npub(key: app))","nc":"\#(hex(nc))","name":"FIPS VNC"}"#.utf8)
        }
    }

    static let unclear = Trouble(message: "FIPS Node didn't prove its key, so nothing was sent. Another app on this device may be answering in its place.", step: .fipsNodeHere)
    static let tooOld = Trouble(message: "This FIPS Node can't prove its key. Update FIPS Node, then try again.", step: .fipsNodeHere)
    static let stopped = Trouble(message: "FIPS Node is installed, but its node isn't running yet.", step: .fipsNodeHere, retry: true)
    static let restarted = Trouble(message: "FIPS Node restarted while connecting, so nothing was sent.", retry: true)
    static let changed = Trouble(message: "FIPS Node's key isn't the one you pasted before, so no login was sent. Another app may be answering in its place. If you set FIPS Node up again yourself, tap Forget under FIPS Node, then connect and paste the new npub.", step: .fipsNodeHere)
    static let different = Trouble(message: "The npub you pasted isn't the one that answered, so nothing was sent. Another app on this device may be posing as FIPS Node. Turn FIPS Node on, then connect, copy its npub again and paste it.", step: .fipsNodeHere)
    static let unreadable = Trouble(message: "This device's Keychain didn't give back the FIPS Node npub you pasted, so nothing was sent. Unlock the device, then try again.")
    static let unsaved = Trouble(message: "This device's Keychain didn't save the FIPS Node npub you pasted, so nothing was sent.")
    static let forgotten = Trouble(message: "You haven't pasted this FIPS Node's npub yet. Close this and connect again.")

    /// Ask the bridge once. Blocks, so never on the main thread.
    static func hello(bridge: UInt16, timeout: TimeInterval = 2) throws -> Hello {
        let q = Question.fresh()
        guard let reply = StreamHop.askBridge(q.request, timeout: timeout, bridge: bridge) else {
            switch FipsNodeRoute.state(bridge: bridge) {
            case .off: throw StreamHop.notOn
            case .stopped: throw stopped
            case .on: throw tooOld
            }
        }
        return try check(reply, to: q)
    }

    /// The answer to `q`, or why it proves nothing (pure, tested).
    static func check(_ reply: Data, to q: Question) throws -> Hello {
        guard let o = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              (o["v"] as? NSNumber)?.intValue == 2, o["op"] as? String == "hello" else { throw unclear }
        switch o["error"] as? String {
        case nil: break
        case "node_stopped": throw stopped
        case "api_level": throw Trouble(message: "This FIPS Node and FIPS VNC don't match. Update both apps.", step: .fipsNodeHere)
        default: throw unclear
        }
        guard o["ok"] as? String == "hello", (o["api"] as? NSNumber)?.intValue == 1,
              let node = o["node"] as? String, let key = MeshName.key(npub: node),
              let run = o["run"] as? String, unhex(run, 8) != nil,
              let ns = (o["ns"] as? String).flatMap({ unhex($0, 16) }),
              let sig = (o["sig"] as? String).flatMap({ unhex($0, 64) }) else { throw unclear }
        let digest = Data(SHA256.hash(data: Data("fipsnode-bridge/1/node".utf8) + q.nc + ns + q.app))
        guard signed(digest, sig, by: key) else { throw unclear }
        return Hello(node: node, run: run)
    }

    // MARK: The npub the user copied in FIPS Node

    enum Pasted: Equatable { case same, different, notAnNpub(String) }

    /// Is the pasted text this npub, character for character? Only spaces and
    /// line breaks around it are ignored.
    static func pasted(_ text: String?, is node: String) -> Pasted {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .notAnNpub("There's no text to paste. Copy the npub in FIPS Node first.") }
        guard MeshName.key(npub: t) != nil else { return .notAnNpub("What you pasted isn't an npub. Tap Copy next to the address on FIPS Node's Home, then paste it here.") }
        return t == node ? .same : .different
    }

    // MARK: BIP-340, by libsecp256k1

    private static func point(_ x: Data) -> secp256k1_xonly_pubkey? {
        var p = secp256k1_xonly_pubkey()
        return secp256k1_xonly_pubkey_parse(secp256k1_context_static, &p, [UInt8](x)) == 1 ? p : nil
    }

    static func signed(_ digest: Data, _ sig: Data, by key: Data) -> Bool {
        guard digest.count == 32, sig.count == 64, key.count == 32, var p = point(key) else { return false }
        return secp256k1_schnorrsig_verify(secp256k1_context_static, [UInt8](sig), [UInt8](digest), 32, &p) == 1
    }

    // MARK: Bytes

    /// From the system's secure generator.
    private static func random(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }
    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    static func unhex(_ s: String, _ bytes: Int) -> Data? {
        let u = Array(s.utf8)
        guard u.count == bytes * 2, u.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let v = u.map { $0 < 97 ? $0 - 48 : $0 - 87 }
        return Data((0..<bytes).map { v[2 * $0] << 4 | v[2 * $0 + 1] })
    }
}

/// The FIPS Node key the user compared by pasting it, in the Keychain. Only the
/// user's own tap writes it or takes it away.
enum NodePin {
    /// The Keychain items, by account; tests pass a stand-in.
    struct Items {
        var read: (String) -> KeyStore.Lookup = { KeyStore.lookup($0, service: service) }
        var write: (String, String) -> Bool = { KeyStore.write($0, account: $1, service: service) }
        var delete: (String) -> Void = { KeyStore.delete($0, service: service) }
    }

    private static let service = "media.loge.fipsvnc.fips-node", account = "npub.pasted"
    /// Where build 2 kept a key compared by eye. Never read: it's compared again.
    private static let byEye = "npub"

    static func read(_ items: Items = Items()) -> KeyStore.Lookup { items.read(account) }
    static func save(_ npub: String, _ items: Items = Items()) -> Bool {
        items.delete(byEye)
        return items.write(npub, account)
    }
    static func forget(_ items: Items = Items()) { [byEye, account].forEach(items.delete) }
}
