import Foundation
import Darwin

/// The "FIPS Node stream" route (iPhone and iPad): FIPS Node's bridge op
/// `stream` (fips-apple docs/BRIDGE_CONTRACT.md) gives a one-use 127.0.0.1
/// port that FIPS Node's own node splices to the Mac's npub:5900. Nothing is
/// dialed through the kernel's routing, so no LAN, Router Advertisement or
/// other VPN can carry the login off-mesh (audit S3, by construction).
///
/// The hop is strict: this app's first line on the port is the token, and the
/// node's first line back must be the proof it gave with the offer. Anything
/// else and the session stops before RoyalVNCKit sends a byte.
///
/// RoyalVNCKit dials a host and port itself (it has no way to take our
/// socket), so the checked socket is spliced to a loopback port of ours that
/// takes one connection and stays ours until the session ends.
enum StreamHop {
    struct Offer: Equatable {
        let local: UInt16
        let token: String
        let proof: String
    }

    private static func refused(_ m: String, _ step: SetupStep? = nil, retry: Bool = false) -> Trouble {
        Trouble(message: m, step: step, retry: retry)
    }

    /// FIPS Node's bridge. Debug builds can point at a stand-in
    /// (`-fipsvnc.bridgePort`); Release always uses the real one.
    static let bridgePort: UInt16 = {
        #if DEBUG
        if let p = UInt16(exactly: UserDefaults.standard.integer(forKey: "fipsvnc.bridgePort")), p > 0 { return p }
        #endif
        return 4240
    }()

    /// The bridge contract's v1 `stream` request.
    static func request(npub: String, port: UInt16) -> Data {
        Data(#"{"v":1,"op":"stream","npub":"\#(npub)","port":\#(port),"app":"FIPS VNC"}"#.utf8)
    }

    /// How long RoyalVNCKit has to connect to our loopback port.
    static let acceptWait: TimeInterval = 10

    /// The bridge's answer to `stream`, or why not (pure, tested).
    static func parseOffer(_ reply: Data, npub: String, port: UInt16) throws -> Offer {
        guard let o = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any], o["op"] as? String == "stream" else {
            throw refused("FIPS Node gave an answer FIPS VNC doesn't understand. Update both apps.")
        }
        if let e = o["error"] as? String {
            switch e {
            case "not_connected": throw refused("FIPS Node is installed, but its node isn't running yet.", .fipsNodeHere, retry: true)
            case "invalid_name", "invalid_input": throw refused("FIPS Node doesn't accept that npub. Check it under Edit.")
            case "no_service": throw refused("That npub is this device's own FIPS Node, not the Mac's. Change it under Edit.")
            case "refused": throw refused("FIPS Node has too many connections open right now. Try again in a moment.", retry: true)
            case "unsupported": throw refused("This FIPS Node can't open streams. Update FIPS Node.", .fipsNodeHere)
            default: throw refused("FIPS Node refused the connection.")
            }
        }
        guard (o["v"] as? NSNumber)?.intValue == 1, o["ok"] as? String == "stream", o["npub"] as? String == npub, (o["port"] as? NSNumber)?.intValue == Int(port),
              let l = (o["local"] as? NSNumber)?.intValue, let local = UInt16(exactly: l), local > 0,
              let token = o["token"] as? String, isToken(token), let proof = o["proof"] as? String, isToken(proof)
        else { throw refused("FIPS Node's answer didn't match the request, so nothing was sent.") }
        return Offer(local: local, token: token, proof: proof)
    }

    /// No bridge answer: FIPS Node isn't installed, or isn't on.
    static let notOn = Trouble(message: "FIPS VNC connects through FIPS Node. Install FIPS Node on this device and turn it on, then try again.",
                               step: .fipsNodeHere, retry: true)

    static func isToken(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Ask FIPS Node's bridge for a stream to `npub:port`.
    static func ask(npub: String, port: UInt16, timeout: TimeInterval = 3, bridge: UInt16 = bridgePort) throws -> Offer {
        let n = MeshName.clean(npub)
        // Only a real npub reaches the request text.
        guard MeshName.key(npub: n) != nil else { throw refused("That isn't a valid npub. Check it under Edit.") }
        guard let reply = askBridge(request(npub: n, port: port), timeout: timeout, bridge: bridge) else { throw notOn }
        return try parseOffer(reply, npub: n, port: port)
    }

    /// One datagram to the bridge and its answer, or nil for none.
    static func askBridge(_ request: Data, timeout: TimeInterval, bridge: UInt16) -> Data? {
        let req = [UInt8](request)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = loopback(bridge)
        // connect(): only the bridge's own address and port can answer.
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok, send(fd, req, req.count, 0) == req.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 9216)
        let got = recv(fd, &buf, buf.count, 0)
        return got > 0 ? Data(buf[..<got]) : nil
    }

    /// Connect to the offer's port, send the token, check the proof. The
    /// returned socket is spliced to the Mac's npub:port.
    static func open(_ offer: Offer, timeout: TimeInterval = 5) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw refused("No socket for the stream.") }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = loopback(offer.local)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        let line = Array("\(offer.token)\n".utf8)
        guard ok, send(fd, line, line.count, 0) == line.count, let back = readLine(fd), back == offer.proof else {
            close(fd)
            throw refused("FIPS Node's connection didn't prove itself, so nothing was sent.")
        }
        tv = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// One line (at most 64 bytes), read a byte at a time so nothing after the
    /// newline is consumed.
    static func readLine(_ fd: Int32) -> String? {
        var out: [UInt8] = []
        var b: UInt8 = 0
        while out.count <= 64 {
            guard recv(fd, &b, 1, 0) == 1 else { return nil }
            if b == 10 { return String(decoding: out, as: UTF8.self) }
            out.append(b)
        }
        return nil
    }

    /// A 127.0.0.1 port spliced to `upstream` (which it owns) for its first
    /// connection within `acceptWait`. Any other connection is closed at once.
    /// The port stays bound until `cancel()`, even after the splice ended:
    /// were it given up earlier, another app could take the same number and
    /// receive the login RoyalVNCKit sends there. `cancel()` closes everything
    /// at once, so a disconnect never leaves a loopback port open (Tron M1).
    final class Forward {
        let port: UInt16
        private let lock = NSLock()
        private var live = true          // false once the thread has closed everything
        private var cancelled = false
        private var farEnded = false    // the Mac's side of the stream is over
        private var farEnd: (() -> Void)?
        private var conn: Int32 = -1     // the accepted loopback connection
        private let upstream: Int32
        private let wakeR: Int32, wakeW: Int32

        fileprivate init(port: UInt16, listener l: Int32, upstream: Int32, wake: (Int32, Int32)) {
            self.port = port
            self.upstream = upstream
            (wakeR, wakeW) = wake
            Thread.detachNewThread { [self] in run(l) }
        }

        private func run(_ l: Int32) {
            let spliced = DispatchGroup()
            let end = DispatchTime.now() + StreamHop.acceptWait
            var waiting = true   // for the one connection
            var errors = 0
            while true {
                var ms: Int32 = -1
                if waiting {
                    let now = DispatchTime.now()
                    ms = now < end ? Int32((end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000) + 1 : 0
                }
                var pfd = [pollfd(fd: l, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeR, events: Int16(POLLIN), revents: 0)]
                let n = poll(&pfd, 2, ms)
                if pfd[1].revents != 0 { break }   // cancelled
                if n == 0 { waiting = false; endFar(); continue }   // nobody came: no login may use it now
                guard n > 0 else { if errno == EINTR { continue }; break }
                let c = accept(l, nil, nil)
                guard c >= 0 else {
                    if errno == EAGAIN || errno == EINTR { continue }
                    // iOS can take a stopped app's sockets away. Without the
                    // port, nothing may use this route any more.
                    errors += 1
                    if errors > 20 { break }
                    usleep(10_000)
                    continue
                }
                errors = 0
                guard waiting else { close(c); continue }
                waiting = false
                take(c, spliced)
            }
            close(l)
            lock.lock()
            if conn >= 0 { shutdown(conn, SHUT_RDWR) }
            shutdown(upstream, SHUT_RDWR)
            lock.unlock()
            spliced.wait()
            endFar()
            lock.lock()
            if conn >= 0 { close(conn) }
            close(upstream); close(wakeR); close(wakeW)
            conn = -1; live = false
            lock.unlock()
        }

        private func take(_ c: Int32, _ spliced: DispatchGroup) {
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)   // the listener's flag carries over
            lock.lock(); conn = c; lock.unlock()
            spliced.enter()
            Thread.detachNewThread { [self] in
                StreamHop.splice(c, upstream, close: false) { [self] in endFar() }
                spliced.leave()
            }
        }

        /// Close the port now; a splice already running ends too.
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            guard live, !cancelled else { return }
            cancelled = true
            var b: UInt8 = 1
            _ = write(wakeW, &b, 1)
            if conn >= 0 { shutdown(conn, SHUT_RDWR) }
            shutdown(upstream, SHUT_RDWR)
        }

        private func endFar() {
            lock.lock()
            farEnded = true
            let tell = farEnd
            farEnd = nil
            lock.unlock()
            tell?()
        }

        /// Call `tell` once, when the Mac's side ends (at once if it has).
        /// RoyalVNCKit doesn't read while it waits for a login, so it can't
        /// see a line that dies then.
        func onFarEnd(_ tell: @escaping () -> Void) {
            lock.lock()
            let over = farEnded
            if !over { farEnd = tell }
            lock.unlock()
            if over { tell() }
        }

        /// The stream can still carry a login to the Mac.
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return live && !cancelled && !farEnded }

        /// True until the port and both sockets are closed (tests).
        var isLive: Bool { lock.lock(); defer { lock.unlock() }; return live }
    }

    static func forward(_ upstream: Int32) throws -> Forward {
        let l = socket(AF_INET, SOCK_STREAM, 0)
        guard l >= 0 else { close(upstream); throw refused("No local socket.") }
        var addr = loopback(0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(l, $0, len) == 0 && listen(l, 4) == 0 && getsockname(l, $0, &len) == 0
            }
        }
        var wake: [Int32] = [-1, -1]
        // A caller gone between poll and accept must not block the loop.
        guard bound, fcntl(l, F_SETFL, O_NONBLOCK) == 0, pipe(&wake) == 0 else { close(l); close(upstream); throw refused("No local port.") }
        return Forward(port: UInt16(bigEndian: addr.sin_port), listener: l, upstream: upstream, wake: (wake[0], wake[1]))
    }

    /// Copy both ways until both sides end, then close both. `bEnded` runs when
    /// nothing more comes from `b`.
    static func splice(_ a: Int32, _ b: Int32, close closeBoth: Bool = true, bEnded: (() -> Void)? = nil) {
        let done = DispatchGroup()
        for (from, to) in [(a, b), (b, a)] {
            done.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let n = recv(from, &buf, buf.count, 0)
                    if n <= 0 { break }
                    var off = 0
                    while off < n {
                        let w = buf.withUnsafeBytes { send(to, $0.baseAddress! + off, n - off, 0) }
                        if w <= 0 { break }
                        off += w
                    }
                    if off < n { break }
                }
                shutdown(to, SHUT_WR)
                shutdown(from, SHUT_RD)
                if from == b { bEnded?() }
                done.leave()
            }
        }
        done.wait()
        if closeBoth { close(a); close(b) }
    }

    static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }
}
