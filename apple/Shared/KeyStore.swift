import Foundation
import Security

/// Secrets in the Keychain: the node's mesh key (never a Nostr account key)
/// and, when the user asks, a Mac's login password.
/// Tests set FIPSVNC_KEY to a file path and never touch the Keychain.
enum KeyStore {
    static let service = "media.loge.fipsvnc"
    static let meshAccount = "mesh-nsec"

    static func read(_ account: String, service: String = service) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func write(_ value: String, account: String, service: String = service) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: String, service: String = service) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
    }

    /// The node's mesh key: FIPSVNC_KEY's file in tests, else the Keychain,
    /// made on first use.
    static func meshKey(generate: () -> String) -> String {
        if let path = ProcessInfo.processInfo.environment["FIPSVNC_KEY"] {
            let url = URL(fileURLWithPath: path)
            if let k = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
                return k
            }
            let k = generate()
            try? k.write(to: url, atomically: true, encoding: .utf8)
            return k
        }
        if let k = read(meshAccount), !k.isEmpty { return k }
        let k = generate()
        write(k, account: meshAccount)
        return k
    }

    static let passwordService = "media.loge.fipsvnc.mac-login"
}
