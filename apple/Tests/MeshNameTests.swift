import XCTest

final class MeshNameTests: XCTestCase {
    /// The secp256k1 generator key: the vector pinned in fips-core's identity
    /// tests and fips-apple docs/BRIDGE_CONTRACT.md.
    let g = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"

    func testAddressMatchesFipsCore() {
        XCTAssertEqual(MeshName.address(of: g), "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2")
    }

    func testFipsNamesAndCaseAreAccepted() {
        for n in ["\(g).fips", "\(g).fips.", " \(g.uppercased()) ", "\(g)."] {
            XCTAssertEqual(MeshName.address(of: n), "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2", n)
        }
        XCTAssertEqual(MeshName.clean(" \(g.uppercased()).fips. "), g)
    }

    func testTyposAreRefused() {
        var typo = Array(g)
        typo[20] = typo[20] == "q" ? "p" : "q"
        XCTAssertNil(MeshName.address(of: String(typo)))
        XCTAssertNil(MeshName.address(of: String(g.dropLast())))
        XCTAssertNil(MeshName.address(of: "nsec" + g.dropFirst(4)))
        XCTAssertNil(MeshName.address(of: g.replacingOccurrences(of: "x", with: "b")))   // 'b' isn't bech32
        XCTAssertNil(MeshName.address(of: ""))
    }
}
