import Foundation
import Security

/// Secrets in the Keychain: a Mac's login password, when the user asks.
/// The app holds no mesh key: FIPS Node on this device is the node.
enum KeyStore {
    static let service = "media.loge.fipsvnc"

    /// What a Keychain read found.
    enum Lookup: Equatable {
        case found(String)
        case missing
        case failed(OSStatus)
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

    static let passwordService = "media.loge.fipsvnc.mac-login"
}
