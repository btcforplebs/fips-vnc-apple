import XCTest

/// Audit S3: the login may only leave when the kernel would send from FIPS
/// Node's own address. Runs against this machine's real routing table.
final class RouteGuardTests: XCTestCase {
    func testKernelSourceForLoopbackIsLoopback() {
        XCTAssertEqual(RouteGuard.sourceAddress(to: "::1"), "::1")
    }

    func testOwnAddressAsSourcePasses() throws {
        try RouteGuard.check(to: "::1", own: "0:0:0:0:0:0:0:1")   // spelling differs, address same
    }

    func testAnyOtherSourceIsRefused() {
        // A fake FIPS Node answering on 4240 can claim any fd address; the
        // kernel still sends from wherever its route goes. Here the route to
        // ::1 leaves from ::1, never from the claimed address.
        XCTAssertThrowsError(try RouteGuard.check(to: "::1", own: "fd4f:62bb:8258:4f70:c290:8a72:e3d3:8b0d")) {
            XCTAssertEqual($0 as? RouteGuard.Refusal, .offMesh("::1"))
        }
    }

    func testLanUlaWinningTheRouteIsRefused() {
        // A more specific LAN ULA /64 (or a rogue RA) picks the source.
        XCTAssertThrowsError(try RouteGuard.check(to: "fd4f:62bb:8258:4f70:c290:8a72:e3d3:8b0d",
                                                  own: "fd93:2035:439e:7be7:ab1a:b1dd:4549:250b",
                                                  source: { _ in "fd2d:b864:a993::1234" })) {
            XCTAssertEqual($0 as? RouteGuard.Refusal, .offMesh("fd2d:b864:a993::1234"))
        }
    }

    func testNoRouteAndGarbageOwnAreRefused() {
        XCTAssertThrowsError(try RouteGuard.check(to: "fd00::1", own: "fd00::2", source: { _ in nil })) {
            XCTAssertEqual($0 as? RouteGuard.Refusal, .noRoute)
        }
        XCTAssertThrowsError(try RouteGuard.check(to: "::1", own: "not-an-address"))
    }
}
