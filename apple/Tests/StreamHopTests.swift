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
                       ("proof", String(repeating: "Z", count: 32)), ("op", "listen")] {
            var o = good; o[k] = v
            XCTAssertThrowsError(try StreamHop.parseOffer(reply(o), npub: npub, port: 5900), "\(k)=\(v)")
        }
        XCTAssertThrowsError(try StreamHop.parseOffer(reply(["v": 1, "op": "stream", "error": "not_connected"]), npub: npub, port: 5900))
        XCTAssertThrowsError(try StreamHop.parseOffer(Data("junk".utf8), npub: npub, port: 5900))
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
        let local = try StreamHop.forward(fd)
        let c = socket(AF_INET, SOCK_STREAM, 0)
        var a = StreamHop.loopback(local)
        XCTAssertEqual(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        let hi = Array("RFB 003.008\n".utf8); XCTAssertEqual(send(c, hi, hi.count, 0), hi.count)
        XCTAssertEqual(StreamHop.readLine(c), "RFB 003.008", "bytes cross the splice both ways")
        close(c)
    }

    func testWrongProofStopsBeforeAnythingIsSent() {
        let (p, got) = fakeNode(answer: String(repeating: "c", count: 32))
        XCTAssertThrowsError(try StreamHop.open(.init(local: p, token: tok, proof: prf)))
        wait(for: [got], timeout: 2)
    }
}
