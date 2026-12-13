import Foundation
import Darwin

/// Audit S3 for the "Use FIPS Node" route. Pure socket calls, no app state,
/// so the unit tests run it against this Mac's real routing table.
enum RouteGuard {
    /// Audit S3: the fd address is dialed through ordinary system routing, where
    /// a more specific route (a LAN ULA /64, a rogue Router Advertisement,
    /// another VPN) beats FIPS's fd00::/8 and whoever answers gets the Mac
    /// login. So ask the kernel which source address it would use for `dst`
    /// (a connected UDP socket, no packet sent) and refuse unless it is FIPS
    /// Node's own address, which only FIPS Node's tunnel holds.
    static func check(to dst: String, own: String, source: (String) -> String? = { sourceAddress(to: $0) }) throws {
        guard let src = source(dst) else { throw Refusal.noRoute }
        guard let mine = canonical(own), src == mine else { throw Refusal.offMesh(src) }
    }

    enum Refusal: LocalizedError, Equatable {
        case noRoute, offMesh(String)
        var errorDescription: String? {
            switch self {
            case .noRoute: "No route to the Mac's FIPS address. Is FIPS Node connected?"
            case .offMesh(let src): "Stopped: this network would carry the connection outside FIPS (from \(src)), so your Mac login was not sent."
            }
        }
    }

    /// The source address the kernel picks for `dst` right now, canonical form.
    static func sourceAddress(to dst: String, port: UInt16 = 5900) -> String? {
        var to = sockaddr_in6()
        to.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        to.sin6_family = sa_family_t(AF_INET6)
        to.sin6_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET6, dst, &to.sin6_addr) == 1 else { return nil }
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
        guard ok else { return nil }
        var me = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let got = withUnsafeMutablePointer(to: &me) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) == 0 }
        }
        guard got else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &me.sin6_addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    /// One spelling per IPv6 address, so string compare is address compare.
    static func canonical(_ a: String) -> String? {
        var in6 = in6_addr()
        guard inet_pton(AF_INET6, a, &in6) == 1 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &in6, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }
}
