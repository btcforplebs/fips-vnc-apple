import Foundation
import Darwin

/// The Mac's route: through FIPS Node's own tunnel (its VPN), straight to the
/// Mac's fd address. FIPS VNC has no node of its own, so it needs FIPS Node
/// installed and on, on this device (iPhone and iPad use `StreamHop`).
enum FipsNodeRoute {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }

        /// What the user sees when FIPS Node doesn't answer.
        static let notOn = Failure(message: StreamHop.notOn)
    }

    /// FIPS Node's bridge (docs/BRIDGE_CONTRACT.md): UDP 127.0.0.1:4240,
    /// `{"v":1,"op":"status"}`. No answer in about a second = not running.
    static func isRunning(timeout: TimeInterval = 1) -> Bool { ownAddress(timeout: timeout) != nil }

    /// FIPS Node's own mesh address from bridge `status` (`"address":"fd…"`),
    /// or nil when it isn't running. Only a candidate: any local app can answer
    /// on 4240, so `RouteGuard.check` must still see the kernel use this address.
    static func ownAddress(timeout: TimeInterval = 1) -> String? {
        guard let reply = status(timeout: timeout), reply.contains(#""running":true"#),
              let obj = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
              let a = obj["address"] as? String, let v6 = RouteGuard.canonical(a), v6.hasPrefix("fd") else { return nil }
        return v6
    }

    private static func status(timeout: TimeInterval) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(4240).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let req = Array(#"{"v":1,"op":"status","app":"FIPS VNC"}"#.utf8)
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, req, req.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == req.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 9216)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return String(decoding: buf[..<n], as: UTF8.self)
    }

    /// Look the name up once through the system resolver, so FIPS Node learns
    /// the far key (a node two hops away is otherwise "no route"), then hand
    /// back the fd address to dial.
    static func prepare(npub: String) throws -> String {
        let n = MeshName.clean(npub)
        guard let addr = MeshName.address(of: n) else { throw Failure(message: "That isn't a valid npub.") }
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET6, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo("\(n).fips", "5900", &hints, &res) == 0 { freeaddrinfo(res) }
        return addr
    }
}
