import Foundation
import Darwin

/// Audit S3 for the "Use FIPS Node" route. Pure socket calls, no app state,
/// so the unit tests run it against this Mac's real routing table.
enum RouteGuard {
    /// Audit S3: the fd address is dialed through ordinary system routing, where
    /// a more specific route (a LAN ULA /64, a rogue Router Advertisement,
    /// another VPN) beats FIPS's fd00::/8 and whoever answers gets the Mac
    /// login. Two kernel answers must both point at FIPS Node's tunnel:
    /// - the source address it would use for `dst` (a connected UDP socket, no
    ///   packet sent) is FIPS Node's own address, and
    /// - the interface its route for `dst` leaves by (PF_ROUTE RTM_GET, no
    ///   root) is the one and only interface holding that address.
    /// Source alone is not enough (Tron M1 on e142d5b): source selection ranks
    /// scope above "same interface", so with a rogue on-link route on an
    /// IPv4-only LAN the fd address is still picked as source while packets
    /// leave by en0. Another interface claiming the same fd address (it is
    /// public: anyone can derive it from the npub) is refused too.
    static func check(to dst: String, own: String,
                      source: (String) -> String? = { sourceAddress(to: $0) },
                      routeIndex: (String) -> UInt32? = { routeInterface(to: $0) },
                      holders: (String) -> [UInt32] = { interfaces(holding: $0) }) throws {
        guard let src = source(dst) else { throw Refusal.noRoute }
        guard let mine = canonical(own), src == mine else { throw Refusal.offMesh(src) }
        let held = holders(mine)
        guard held.count == 1, let tunnel = held.first else { throw Refusal.addressNotUnique(held.count) }
        guard let out = routeIndex(dst) else { throw Refusal.noRoute }
        guard out == tunnel else { throw Refusal.wrongInterface(ifName(out)) }
    }

    enum Refusal: LocalizedError, Equatable {
        case noRoute, offMesh(String), wrongInterface(String), addressNotUnique(Int)
        var errorDescription: String? {
            switch self {
            case .wrongInterface(let i): "Stopped: this network would carry the connection outside FIPS (out by \(i)), so your Mac login was not sent."
            case .addressNotUnique(let n): "Stopped: \(n) network interfaces claim FIPS Node's address, so your Mac login was not sent."
            case .noRoute: "No route to the Mac's FIPS address. Is FIPS Node connected?"
            case .offMesh(let src): "Stopped: this network would carry the connection outside FIPS (from \(src)), so your Mac login was not sent."
            }
        }
    }

    /// Indexes of the interfaces that hold `addr` (canonical) right now.
    static func interfaces(holding addr: String) -> [UInt32] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [UInt32] = []
        var p = head
        while let i = p {
            defer { p = i.pointee.ifa_next }
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
            var a6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &a6, &buf, socklen_t(buf.count)) != nil, String(cString: buf) == addr else { continue }
            let idx = if_nametoindex(i.pointee.ifa_name)
            if idx != 0, !out.contains(idx) { out.append(idx) }
        }
        return out
    }

    static func ifName(_ index: UInt32) -> String {
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        return if_indextoname(index, &buf) != nil ? String(cString: buf) : "interface \(index)"
    }

    /// The interface index the kernel's route for `dst` uses (PF_ROUTE RTM_GET).
    /// macOS only: the iOS SDK has no `net/route.h`, and on iPhone and iPad
    /// "Use FIPS Node" is the bridge stream, which never uses kernel routing.
    /// Elsewhere this is nil, so `check` refuses (fails closed).
    static func routeInterface(to dst: String) -> UInt32? {
        #if os(macOS)
        var to = sockaddr_in6()
        to.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        to.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, dst, &to.sin6_addr) == 1 else { return nil }
        let fd = socket(PF_ROUTE, SOCK_RAW, AF_INET6)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let hdr = MemoryLayout<rt_msghdr>.size
        let sa = MemoryLayout<sockaddr_in6>.size   // 28, rounded to 32 on the wire
        let saWire = (sa + 3) & ~3
        var msg = [UInt8](repeating: 0, count: hdr + saWire)
        let seq = Int32.random(in: 1...Int32.max)
        msg.withUnsafeMutableBytes { raw in
            let m = raw.baseAddress!.assumingMemoryBound(to: rt_msghdr.self)
            m.pointee.rtm_msglen = UInt16(hdr + saWire)
            m.pointee.rtm_version = UInt8(RTM_VERSION)
            m.pointee.rtm_type = UInt8(RTM_GET)
            m.pointee.rtm_addrs = RTA_DST
            m.pointee.rtm_flags = RTF_UP | RTF_HOST
            m.pointee.rtm_seq = seq
            withUnsafeBytes(of: &to) { raw.baseAddress!.advanced(by: hdr).copyMemory(from: $0.baseAddress!, byteCount: sa) }
        }
        guard write(fd, msg, msg.count) == msg.count else { return nil }
        let me = getpid()
        var buf = [UInt8](repeating: 0, count: 2048)
        for _ in 0..<16 {
            let n = read(fd, &buf, buf.count)
            guard n >= hdr else { return nil }
            let (pid, s, err, idx, type) = buf.withUnsafeBytes { raw -> (pid_t, Int32, Int32, UInt16, UInt8) in
                let m = raw.baseAddress!.assumingMemoryBound(to: rt_msghdr.self).pointee
                return (m.rtm_pid, m.rtm_seq, m.rtm_errno, m.rtm_index, m.rtm_type)
            }
            guard pid == me, s == seq, type == UInt8(RTM_GET) else { continue }
            guard err == 0, idx != 0 else { return nil }
            return UInt32(idx)
        }
        return nil
        #else
        return nil
        #endif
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
