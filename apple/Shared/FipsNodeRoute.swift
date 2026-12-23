import Foundation
import Darwin

/// The Mac's route: through FIPS Node's own tunnel (its VPN), straight to the
/// Mac's fd address. FIPS VNC has no node of its own, so it needs FIPS Node
/// installed and on, on this device (iPhone and iPad use `StreamHop`).
enum FipsNodeRoute {
    /// What bridge `status` says about FIPS Node on this device.
    enum State: Equatable {
        case off, stopped, on(npub: String, address: String)
        var npub: String? { if case .on(let n, _) = self { n } else { nil } }
    }

    /// FIPS Node's bridge (docs/BRIDGE_CONTRACT.md): UDP 127.0.0.1:4240,
    /// `{"v":1,"op":"status"}`. No answer in about a second = not running.
    /// Only a hint: any local app can answer on 4240, so `RouteGuard.check`
    /// must still see the kernel use this address.
    static func state(timeout: TimeInterval = 1, bridge: UInt16 = StreamHop.bridgePort) -> State {
        guard let d = status(timeout: timeout, bridge: bridge) else { return .off }
        return parse(d)
    }

    static func parse(_ d: Data) -> State {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              o["op"] as? String == "status", o["ok"] as? String == "status" else { return .off }
        guard o["running"] as? Bool == true else { return .stopped }
        guard let n = o["npub"] as? String, MeshName.key(npub: n) != nil,
              let a = o["address"] as? String, let v6 = RouteGuard.canonical(a), v6 == MeshName.address(of: n) else { return .off }
        return .on(npub: n, address: v6)
    }

    private static func status(timeout: TimeInterval, bridge: UInt16) -> Data? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = StreamHop.loopback(bridge)
        let req = Array(#"{"v":1,"op":"status","app":"FIPS VNC"}"#.utf8)
        // connect(): only the bridge's own address and port can answer.
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok, send(fd, req, req.count, 0) == req.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 9216)
        let n = recv(fd, &buf, buf.count, 0)
        return n > 0 ? Data(buf[..<n]) : nil
    }

    /// Look the name up once through the system resolver, so FIPS Node learns
    /// the far key (a node two hops away is otherwise "no route"), then hand
    /// back the fd address to dial.
    static func prepare(npub: String) throws -> String {
        let n = MeshName.clean(npub)
        guard let addr = MeshName.address(of: n) else { throw Trouble(message: "That isn't a valid npub. Check it under Edit.") }
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET6, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo("\(n).fips", "5900", &hints, &res) == 0 { freeaddrinfo(res) }
        return addr
    }
}
