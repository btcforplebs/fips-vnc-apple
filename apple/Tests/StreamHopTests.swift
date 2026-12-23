import XCTest
import Darwin

/// The FIPS Node stream route: the bridge's answer and the strict hop.
final class StreamHopTests: XCTestCase {
    let npub = "npub1lqycjfwp2qwww7lhjsc4w3xnvzup2w8vy25wt56w0egm7ga5vv9sluz3wc"
    let tok = String(repeating: "a", count: 32), prf = String(repeating: "b", count: 32)

    func reply(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }

    func testOfferParses() throws {
        let o = try StreamHop.parseOffer(reply(["v": 1, "op": "stream", "ok": "stream", "npub": npub, "port": 5900,
                                                "local": 41234, "token": tok, "proof": prf]), npub: npub, port: 5900)
        XCTAssertEqual(o, .init(local: 41234, token: tok, proof: prf))
    }

    func testMismatchedOrBrokenOffersAreRefused() {
        let good: [String: Any] = ["v": 1, "op": "stream", "ok": "stream", "npub": npub, "port": 5900, "local": 41234, "token": tok, "proof": prf]
        for (k, v) in [("npub", "npub1other" as Any), ("port", 22), ("local", 0), ("local", 70000), ("token", "short"),
                       ("proof", String(repeating: "Z", count: 32)), ("op", "listen"), ("v", 2), ("ok", "status")] {
            var o = good; o[k] = v
            XCTAssertThrowsError(try StreamHop.parseOffer(reply(o), npub: npub, port: 5900), "\(k)=\(v)")
        }
        XCTAssertThrowsError(try StreamHop.parseOffer(reply(["v": 1, "op": "stream", "error": "not_connected"]), npub: npub, port: 5900))
        XCTAssertThrowsError(try StreamHop.parseOffer(Data("junk".utf8), npub: npub, port: 5900))
    }

    /// docs/BRIDGE_CONTRACT.md, `stream`: v1, these keys and no others.
    func testRequestIsTheContractsV1Stream() throws {
        let d = StreamHop.request(npub: npub, port: 5900)
        XCTAssertLessThanOrEqual(d.count, 512)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: d) as? NSDictionary)
        XCTAssertEqual(o, ["v": 1, "op": "stream", "npub": npub, "port": 5900, "app": "FIPS VNC"])
    }

    /// Every error the contract lists, and which setup step it proves.
    func testContractErrors() {
        let want: [(String, SetupStep?, Bool)] = [("not_connected", .fipsNodeHere, true), ("refused", nil, true), ("invalid_name", nil, false),
                                                  ("invalid_input", nil, false), ("no_service", nil, false), ("unsupported", .fipsNodeHere, false)]
        for (code, step, retry) in want {
            XCTAssertThrowsError(try StreamHop.parseOffer(reply(["v": 1, "op": "stream", "error": code]), npub: npub, port: 5900)) {
                XCTAssertEqual(($0 as? Trouble)?.step, step, code)
                XCTAssertEqual(($0 as? Trouble)?.retry, retry, code)
            }
        }
    }

    func testABadNpubNeverReachesTheBridge() {
        XCTAssertThrowsError(try StreamHop.ask(npub: npub + #"","port":22,"x":""#, port: 5900, bridge: 1)) {
            XCTAssertNotEqual($0 as? Trouble, StreamHop.notOn)
        }
    }

    /// A fake node port: expects the token line, answers `answer`, then echoes.
    func fakeNode(answer: String) -> (UInt16, XCTestExpectation) {
        let l = socket(AF_INET, SOCK_STREAM, 0)
        var a = StreamHop.loopback(0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = Darwin.bind(l, $0, len); _ = Darwin.listen(l, 1); return getsockname(l, $0, &len) } }
        let got = expectation(description: "token line")
        Thread.detachNewThread { [tok] in
            let c = Darwin.accept(l, nil, nil); close(l)
            if StreamHop.readLine(c) == tok { got.fulfill() }
            let ans = Array("\(answer)\n".utf8); _ = send(c, ans, ans.count, 0)
            var b = [UInt8](repeating: 0, count: 64)
            while true { let n = recv(c, &b, b.count, 0); if n <= 0 { break }; _ = send(c, b, n, 0) }
            close(c)
        }
        return (UInt16(bigEndian: a.sin_port), got)
    }

    func testRightProofSplicesThrough() throws {
        let (p, got) = fakeNode(answer: prf)
        let fd = try StreamHop.open(.init(local: p, token: tok, proof: prf))
        wait(for: [got], timeout: 2)
        let fwd = try StreamHop.forward(fd)
        let c = socket(AF_INET, SOCK_STREAM, 0)
        var a = StreamHop.loopback(fwd.port)
        XCTAssertEqual(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        let hi = Array("RFB 003.008\n".utf8); XCTAssertEqual(send(c, hi, hi.count, 0), hi.count)
        XCTAssertEqual(StreamHop.readLine(c), "RFB 003.008", "bytes cross the splice both ways")
        XCTAssertTrue(dropped(fwd.port), "one-shot: a second connection gets nothing")
        XCTAssertEqual(rebind(fwd.port), "EADDRINUSE EADDRINUSE", "the port stays ours during the session")
        var tv = timeval(tv_sec: 2, tv_usec: 0)   // a broken cancel fails, never hangs
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        fwd.cancel()   // disconnect mid-splice: both sides end
        var b: UInt8 = 0
        XCTAssertEqual(recv(c, &b, 1, 0), 0, "cancel ends a running splice (EOF, not a timeout)")
        XCTAssertTrue(waitDead(fwd))
        close(c)
    }

    func connects(_ port: UInt16) -> Bool {
        let c = socket(AF_INET, SOCK_STREAM, 0); defer { close(c) }
        var a = StreamHop.loopback(port)
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    /// Connects, and is closed without a byte.
    func dropped(_ port: UInt16) -> Bool {
        let c = socket(AF_INET, SOCK_STREAM, 0); defer { close(c) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = StreamHop.loopback(port), b: UInt8 = 0
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
        let n = recv(c, &b, 1, 0)
        return ok && (n == 0 || (n < 0 && errno == ECONNRESET))
    }

    /// Another process tries to take the port, with each reuse option.
    func rebind(_ port: UInt16) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-c", """
        import errno, socket, sys
        r = []
        for o in (socket.SO_REUSEADDR, socket.SO_REUSEPORT):
            s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, o, 1)
            try: s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); r.append("taken")
            except OSError as e: r.append(errno.errorcode[e.errno])
            s.close()
        print(*r)
        """, String(port)]
        p.standardOutput = out
        guard (try? p.run()) != nil else { return "no python" }
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Mac's side ended, but the session hasn't: the number is still ours,
    /// and nothing may be sent through it. Free again after `cancel()`.
    func testThePortIsHeldUntilTheSessionEnds() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let fwd = try StreamHop.forward(sv[0])
        let c = socket(AF_INET, SOCK_STREAM, 0); defer { close(c) }
        var a = StreamHop.loopback(fwd.port)
        XCTAssertEqual(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        close(sv[1])
        for _ in 0..<40 where fwd.isOpen { usleep(50_000) }
        XCTAssertFalse(fwd.isOpen)
        XCTAssertEqual(rebind(fwd.port), "EADDRINUSE EADDRINUSE")
        XCTAssertTrue(dropped(fwd.port))
        fwd.cancel()
        XCTAssertTrue(waitDead(fwd))
        XCTAssertFalse(connects(fwd.port))
    }

    func waitDead(_ f: StreamHop.Forward) -> Bool {
        for _ in 0..<40 where f.isLive { usleep(50_000) }
        return !f.isLive
    }

    /// Tron M1: a disconnect before RoyalVNCKit connects closes the port now,
    /// not after acceptWait.
    func testCancelClosesTheUnusedPortAtOnce() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer { close(sv[1]) }
        let fwd = try StreamHop.forward(sv[0])
        XCTAssertTrue(fwd.isLive)
        fwd.cancel()
        XCTAssertTrue(waitDead(fwd), "closed well inside acceptWait")
        XCTAssertFalse(connects(fwd.port), "nobody can take the port after cancel")
    }

    func testWrongProofStopsBeforeAnythingIsSent() {
        let (p, got) = fakeNode(answer: String(repeating: "c", count: 32))
        XCTAssertThrowsError(try StreamHop.open(.init(local: p, token: tok, proof: prf)))
        wait(for: [got], timeout: 2)
    }
}
