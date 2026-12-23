import XCTest

/// Bridge v2 `hello`, on fips-apple's own vector (BridgeV2Vectors.json; its
/// keys are throwaway).
final class NodeProofTests: XCTestCase {
    let node = "npub1rv00xuwn8fh4z6gls54aaksjfwfupftajfwckaevwfz5cn59jl9s2a0w9t"
    let app = "npub1dayaufs8xgarylts5k4ajehk03j8r6xerv9pl6lhhp8wyyuntecs0sa74d"
    let sig = "37938547e2292e6c325ba506e7ce19c5e1557a428b364871610cdf8f118f0e00332dbb275a4cfbd09e9413c6704c396f69e070243a1200f0151204e327e3f2c2"

    var question: NodeProof.Question { .init(nc: Data(0..<16), app: MeshName.key(npub: app)!) }

    func reply(_ change: [String: Any] = [:]) -> Data {
        let o: [String: Any] = ["v": 2, "op": "hello", "ok": "hello", "api": 1, "node": node, "run": "5e1d0c0b0a090807",
                                "ns": "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", "sig": sig]
        return try! JSONSerialization.data(withJSONObject: o.merging(change) { $1 })
    }

    func testTheContractsVectorProvesTheNode() throws {
        XCTAssertEqual(try NodeProof.check(reply(), to: question), .init(node: node, run: "5e1d0c0b0a090807"))
    }

    func testAnythingChangedProvesNothing() {
        let copycat = "npub18deueyq8z9g7gmfktceftfg60ykdfp432rqqappzunhh40xylxsq59tccj"
        for c: [String: Any] in [["node": copycat], ["ns": "f0f1f2f3f4f5f6f7f8f9fafbfcfdfefe"], ["sig": String(repeating: "0", count: 128)],
                                 ["sig": sig.uppercased()], ["sig": "37"], ["v": 1], ["api": 2], ["op": "stream"], ["ok": "status"],
                                 ["run": "5e"], ["node": "npub1x"], ["error": "other"]] {
            XCTAssertThrowsError(try NodeProof.check(reply(c), to: question), "\(c)") { XCTAssertEqual($0 as? Trouble, NodeProof.unclear, "\(c)") }
        }
        // An answer to another question, recorded earlier.
        XCTAssertThrowsError(try NodeProof.check(reply(), to: .init(nc: Data(1..<17), app: question.app)))
        XCTAssertThrowsError(try NodeProof.check(reply(), to: .init(nc: question.nc, app: MeshName.key(npub: node)!)))
        XCTAssertThrowsError(try NodeProof.check(Data("junk".utf8), to: question))
        XCTAssertThrowsError(try NodeProof.check(reply(["error": "node_stopped"]), to: question)) { XCTAssertEqual($0 as? Trouble, NodeProof.stopped) }
    }

    func testEveryQuestionIsFreshAndInTheContractsForm() throws {
        let a = NodeProof.Question.fresh(), b = NodeProof.Question.fresh()
        XCTAssertNotEqual(a.nc, b.nc)
        XCTAssertNotEqual(a.app, b.app)
        XCTAssertLessThanOrEqual(a.request.count, 512)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: a.request) as? [String: Any])
        XCTAssertEqual(Set(o.keys), ["v", "op", "api", "app", "nc", "name"])
        XCTAssertEqual(MeshName.key(npub: o["app"] as? String ?? ""), a.app)
        XCTAssertEqual(NodeProof.unhex(o["nc"] as? String ?? "", 16), a.nc)
    }

    func testNpubsAreWrittenAsTheyAreRead() throws {
        for n in [node, app] { XCTAssertEqual(MeshName.npub(key: try XCTUnwrap(MeshName.key(npub: n))), n) }
    }
}
