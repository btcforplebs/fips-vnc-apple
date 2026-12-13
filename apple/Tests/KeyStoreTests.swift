import XCTest
import Security

/// S1: only a missing key may lead to a new one. A denied, locked or broken
/// Keychain read must throw and leave the stored key alone.
final class KeyStoreTests: XCTestCase {
    func testFoundKeyIsKeptAndNothingIsWritten() throws {
        var generated = 0, stored = 0
        let k = try KeyStore.resolveMeshKey(lookup: .found("nsec1old"), generate: { generated += 1; return "nsec1new" },
                                            store: { _ in stored += 1; return true })
        XCTAssertEqual(k, "nsec1old")
        XCTAssertEqual(generated, 0)
        XCTAssertEqual(stored, 0)
    }

    func testMissingKeyIsMadeAndStored() throws {
        var stored: [String] = []
        let k = try KeyStore.resolveMeshKey(lookup: .missing, generate: { "nsec1new" }, store: { stored.append($0); return true })
        XCTAssertEqual(k, "nsec1new")
        XCTAssertEqual(stored, ["nsec1new"])
    }

    func testAnyOtherErrorThrowsWithoutANewKey() {
        for st in [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecNotAvailable, errSecDecode] {
            var generated = 0, stored = 0
            XCTAssertThrowsError(try KeyStore.resolveMeshKey(lookup: .failed(st), generate: { generated += 1; return "nsec1new" },
                                                             store: { _ in stored += 1; return true }), "status \(st)")
            XCTAssertEqual(generated, 0, "status \(st) made a key")
            XCTAssertEqual(stored, 0, "status \(st) wrote a key")
        }
    }

    func testUnsavedNewKeyIsNotUsed() {
        // A key we couldn't store would give a new npub on every launch.
        XCTAssertThrowsError(try KeyStore.resolveMeshKey(lookup: .missing, generate: { "nsec1new" }, store: { _ in false }))
    }
}
