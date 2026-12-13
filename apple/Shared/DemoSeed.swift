import Foundation

/// Test hook for stills: launch with `-fipsvnc.seed "Name|npub"` to add a
/// Mac, and `-fipsvnc.autoconnect YES` to connect to it at once (no password:
/// only a server without a login gets past the prompt). `-fipsvnc.route
/// fipsNode` connects through FIPS Node instead of this app's own node.
/// Debug builds only: in Release any same-user process could otherwise
/// `defaults write` a Mac in and have it dialled on every launch.
enum DemoSeed {
    @MainActor
    static func applyIfAsked(macs: SavedMacs, session: Session) {
        #if DEBUG
        let d = UserDefaults.standard
        guard let seed = d.string(forKey: "fipsvnc.seed") else { return }
        let parts = seed.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        var mac = macs.macs.first { $0.npub == Mesh.clean(parts[1]) } ?? SavedMac(name: parts[0], npub: Mesh.clean(parts[1]))
        mac.name = parts[0]
        macs.save(mac)
        if d.bool(forKey: "fipsvnc.autoconnect") {
            let route: Session.Route = d.string(forKey: "fipsvnc.route") == "fipsNode" ? .viaFipsNode : .ownNode
            session.connect(name: mac.name, npub: mac.npub, user: "", password: "", route: route)
        }
        #endif
    }
}
