import XCTest

final class DialGateTests: XCTestCase {
    func testCancelWhileDialingStopsTheDial() {
        var gate = DialGate()
        let t = gate.begin()
        XCTAssertTrue(gate.admits(t))
        gate.cancel()
        XCTAssertFalse(gate.admits(t), "a dial cancelled mid-route must never open or log in")
    }

    func testOldDialCannotWinAfterANewOne() {
        var gate = DialGate()
        let old = gate.begin()
        gate.cancel()
        let new = gate.begin()
        XCTAssertFalse(gate.admits(old))
        XCTAssertTrue(gate.admits(new))
    }

    func testNothingAdmittedBeforeADial() {
        XCTAssertFalse(DialGate().admits(0))
    }
}
