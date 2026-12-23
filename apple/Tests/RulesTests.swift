import Network
import RoyalVNCKit
import XCTest

final class RulesTests: XCTestCase {
    func testReconnectIsLimitedAndOnlyASteadySessionEarnsMore() {
        var r = Reconnect()
        XCTAssertEqual((0..<7).map { _ in r.next() }, [1, 2, 4, 8, 15, nil, nil])
        r.dropped(after: 5)
        XCTAssertNil(r.next(), "a link that comes up and dies at once can't dial forever")
        r.dropped(after: 60)
        XCTAssertEqual(r.next(), 1)
    }

    func testCopyPasteIsOffUntilSwitchedOn() {
        // Launch arguments and earlier runs aside, a missing key reads off.
        UserDefaults.standard.removeObject(forKey: CopyPaste.settingKey)
        XCTAssertFalse(CopyPaste.isOn)
        XCTAssertNil(CopyPaste.incoming("secret", on: false))
        XCTAssertEqual(CopyPaste.incoming("café", on: true), "café")
        XCTAssertNil(CopyPaste.incoming("", on: true), "an empty text never clears this device's clipboard")
    }

    func testOutgoingTextIsPlainOrRefusedNeverChangedToSomethingElse() {
        XCTAssertEqual(CopyPaste.outgoing("a\r\nb\rc é"), .text("a\nb\nc é"))
        guard case .text(let t) = CopyPaste.outgoing("cafe\u{301}") else { return XCTFail("refused") }
        XCTAssertEqual(t.data(using: .isoLatin1), Data([0x63, 0x61, 0x66, 0xe9]))
        for bad in [nil, "", "smile 😀", "it’s", String(repeating: "x", count: CopyPaste.limit + 1)] {
            guard case .refused = CopyPaste.outgoing(bad) else { XCTFail("sent \(bad?.prefix(20) ?? "nil")"); continue }
        }
    }

    func testAStepIsNamedOnlyWhenKnown() {
        func t(_ e: Error, sent: Bool = false) -> Trouble { Trouble.from(e, loginSent: sent) }
        let silent = VNCError.ConnectionError.closedDuringHandshake(handshakingPhase: "Receive Protocol Version", underlyingError: nil)
        XCTAssertEqual(t(silent), .silentMac)
        XCTAssertNil(t(silent).step, "off, not sharing and not trusted look the same")
        XCTAssertEqual(t(VNCError.connection(.failed(NWError.posix(.ECONNREFUSED)))).step, .macSharing)
        let bad = t(VNCError.authentication(.securityHandshakingFailed(reason: nil)), sent: true)
        XCTAssertEqual(bad.step, .login)
        XCTAssertTrue(bad.loginRefused)
        XCTAssertFalse(bad.retry, "a refused login is never sent again by itself")
        let ours = t(VNCError.authentication(.ardAuthenticationFailed))
        XCTAssertNil(ours.step, "nothing was sent, so the Mac refused nothing")
        XCTAssertFalse(ours.loginRefused)
        XCTAssertTrue(t(VNCError.connection(.closed)).retry)
        XCTAssertFalse(t(VNCError.connection(.closed), sent: true).retry, "a Mac may just hang up on a bad login")
        func handshake(_ e: VNCError) -> VNCError.ConnectionError { .closedDuringHandshake(handshakingPhase: "Receive Server Init", underlyingError: e) }
        XCTAssertEqual(t(handshake(.protocol(.invalidData)), sent: true), .unreadable, "not a bad login")
        XCTAssertEqual(t(handshake(.protocol(.noData))), .lost)
        XCTAssertFalse(Trouble.unreadable.retry, "a Mac that makes no sense isn't dialed again by itself")
        XCTAssertFalse(t(RouteGuard.Refusal.offMesh("fe80::1")).retry)
        XCTAssertTrue(t(RouteGuard.Refusal.noRoute).retry)
    }

    func testStatusReplies() {
        let npub = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d", addr = "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2"
        func s(_ j: String) -> FipsNodeRoute.State { FipsNodeRoute.parse(Data(j.utf8)) }
        XCTAssertEqual(s(#"{"v":1,"op":"status","ok":"status","running":true,"npub":"\#(npub)","address":"\#(addr)"}"#), .on(npub: npub, address: addr))
        XCTAssertEqual(s(#"{"v":1,"op":"status","ok":"status","running":false,"run_id":"00"}"#), .stopped)
        XCTAssertEqual(s(#"{"v":1,"op":"status","ok":"status","running":true,"npub":"\#(npub)","address":"fd00::1"}"#), .off, "not that npub's address")
        XCTAssertEqual(s("junk"), .off)
    }
}
