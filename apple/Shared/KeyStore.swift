import Foundation
import Security

/// Secrets in the Keychain: the node's mesh key (never a Nostr account key)
/// and, when the user asks, a Mac's login password.
/// Debug runs may set FIPSVNC_KEY to a file path and never touch the Keychain.
enum KeyStore {
    static let service = "media.loge.fipsvnc"
    static let meshAccount = "mesh-nsec"

    /// What a Keychain read found. Only `.missing` may lead to a new key:
    /// a locked, denied or broken read must never replace the node's identity.
    enum Lookup: Equatable {
        case found(String)
        case missing
        case failed(OSStatus)
    }

    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            "Can't read this device's FIPS key from the Keychain (\(status)). Unlock the device or allow access, then try again."
        }
    }

    /// Queries go to the data-protection Keychain (on macOS too: no legacy
    /// login-keychain ACL prompts that change with the build's signature).
    /// An unsigned macOS dev build can't use it (missing entitlement), so
    /// only that build falls back to the login keychain.
    private static func query(_ base: [String: Any], legacy: Bool) -> CFDictionary {
        var q = base
        #if os(macOS)
        if !legacy { q[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return q as CFDictionary
    }

    private static func withFallback(_ op: (_ legacy: Bool) -> OSStatus) -> OSStatus {
        let st = op(false)
        #if os(macOS)
        if st == errSecMissingEntitlement { return op(true) }
        #endif
        return st
    }

    static func lookup(_ account: String, service: String = service) -> Lookup {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account,
                                   kSecReturnData as String: true,
                                   kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        let st = withFallback { legacy in
            out = nil
            return SecItemCopyMatching(query(base, legacy: legacy), &out)
        }
        switch st {
        case errSecSuccess:
            guard let d = out as? Data, let v = String(data: d, encoding: .utf8) else { return .failed(errSecDecode) }
            return .found(v)
        case errSecItemNotFound:
            return .missing
        default:
            return .failed(st)
        }
    }

    /// A saved password, or nil (missing or unreadable: the user types it).
    static func read(_ account: String, service: String = service) -> String? {
        if case .found(let v) = lookup(account, service: service) { return v }
        return nil
    }

    @discardableResult
    static func write(_ value: String, account: String, service: String = service) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        let data = Data(value.utf8)
        let st = withFallback { legacy in
            let upd = SecItemUpdate(query(base, legacy: legacy), [kSecValueData as String: data] as CFDictionary)
            guard upd == errSecItemNotFound else { return upd }
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(query(add, legacy: legacy), nil)
        }
        return st == errSecSuccess
    }

    static func delete(_ account: String, service: String = service) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        _ = withFallback { legacy in SecItemDelete(query(base, legacy: legacy)) }
    }

    /// The node's mesh key: FIPSVNC_KEY's file in tests, else the Keychain.
    /// A new key is made only when there is none; any other Keychain error
    /// throws, so a denied or locked read never changes this device's npub.
    static func meshKey(generate: () -> String) throws -> String {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["FIPSVNC_KEY"] {
            let url = URL(fileURLWithPath: path)
            if let k = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                return k
            }
            let k = generate()
            try? k.write(to: url, atomically: true, encoding: .utf8)
            return k
        }
        #endif
        return try resolveMeshKey(lookup: lookup(meshAccount), generate: generate,
                                  store: { write($0, account: meshAccount) })
    }

    /// meshKey's rule, without the Keychain (tested).
    static func resolveMeshKey(lookup: Lookup, generate: () -> String, store: (String) -> Bool) throws -> String {
        switch lookup {
        case .found(let k) where !k.isEmpty:
            return k
        case .found, .missing:
            let k = generate()
            guard !k.isEmpty, store(k) else { throw Failure(status: errSecIO) }
            return k
        case .failed(let st):
            throw Failure(status: st)
        }
    }

    static let passwordService = "media.loge.fipsvnc.mac-login"
}
