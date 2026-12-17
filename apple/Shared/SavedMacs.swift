import Foundation

struct SavedMac: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var npub: String
    var user: String = ""
    /// A password is in the Keychain for this Mac.
    var remembers = false
}

/// The user's Macs, in UserDefaults (no secrets: passwords are in the Keychain).
@MainActor
final class SavedMacs: ObservableObject {
    @Published private(set) var macs: [SavedMac] = []
    private let key = "savedMacs.v1"

    init() {
        if let d = UserDefaults.standard.data(forKey: key), let m = try? JSONDecoder().decode([SavedMac].self, from: d) {
            macs = m
        }
    }

    func save(_ mac: SavedMac) {
        if let i = macs.firstIndex(where: { $0.id == mac.id }) { macs[i] = mac } else { macs.append(mac) }
        persist()
    }

    func remove(_ mac: SavedMac) {
        KeyStore.delete(mac.npub, service: KeyStore.passwordService)
        macs.removeAll { $0.id == mac.id }
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(macs), forKey: key)
    }

    /// The problem with a typed npub, or nil when it's usable.
    static func problem(npub: String) -> String? {
        let n = MeshName.clean(npub)
        if n.isEmpty { return "Paste the Mac's npub." }
        if !n.hasPrefix("npub1") { return "That should start with npub1." }
        if MeshName.address(of: n) == nil { return "That npub has a typo (its checksum doesn't match)." }
        return nil
    }
}
