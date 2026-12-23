@testable import RoyalVNCKit
import XCTest

/// A Mac login's key agreement (tools/royalvnc.patch), on fixed keys worked out
/// apart from the library: a leading zero byte in any of them is kept.
final class LoginKeysTests: XCTestCase {
    func hex(_ s: String) -> Data { NodeProof.unhex(s, 16)! }

    func testLeadingZeroBytesAreKept() throws {
        for (what, own, shown, shared) in [
            ("none", "4f3d4d0f51dd5d5cdd946658d2511c38", "db2cc6548f7420ae0c4d7a870b84b6a8", "520397802bb4384dce9c432d8aa78c82"),
            ("private", "00094ef6fc2222d22649c1b0c6b5a1c6", "dbcf73d4b4fca6d30d7e647a8e3348fa", "5fb181e259369fcd5c53ee347eb985a3"),
            ("public", "4327de213023580ccbd3f5e06bc15385", "00b2b941d877a9617b96be161b636dee", "887bbb37630d05ea84ee11fb9c201b44"),
            ("shared", "2ef810b92c599859aa4da822f3009a5c", "fb4418991690df2ebb61b63f33a3f11f", "008159b478a4ef3d157ac1a4e173fe4f"),
        ] {
            let k = try XCTUnwrap(VNCProtocol.ARDAuthentication.DiffieHellmanKeyAgreement(
                prime: hex("ffffffffffffffffffffffffffffff61"), generator: Data([0, 2]), peerKey: hex("48b03abdca02c5c502f07e99d4c57a08"),
                keyLength: 16, fixedPrivateKey: hex(own)), what)
            XCTAssertEqual(k.publicKey, hex(shown), what)
            XCTAssertEqual(k.secretKey, hex(shared), what)
        }
    }
}
