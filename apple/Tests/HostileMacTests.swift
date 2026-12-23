@testable import RoyalVNCKit
import XCTest

/// What a hostile Mac can send must end the session, never the app. Run in
/// Release too (README): that's what ships, and where these used to crash.
final class HostileMacTests: XCTestCase {
    /// The bytes a Mac sends, then nothing (`.noData`, as for a line that ended).
    final class Line: NetworkConnectionReading {
        var left: Data
        init(_ b: [UInt8]) { left = Data(b) }
        func read(minimumLength: Int, maximumLength: Int) async throws -> Data {
            guard left.count >= minimumLength else { throw VNCError.protocol(.noData) }
            defer { left = Data(left.dropFirst(maximumLength)) }
            return Data(left.prefix(maximumLength))
        }
    }

    /// New each time: its zlib streams run on from picture to picture.
    var vnc: VNCConnection { VNCConnection(settings: .init(isDebugLoggingEnabled: false, hostname: "127.0.0.1", port: 1, isShared: true, isScalingEnabled: true,
                                            useDisplayLink: false, inputMode: .none, isClipboardRedirectionEnabled: false,
                                            colorDepth: .depth24Bit, frameEncodings: .default)) }

    func screen(_ w: UInt16 = 100, _ h: UInt16 = 100) throws -> VNCFramebuffer {
        try VNCFramebuffer(logger: vnc.logger, size: .init(width: w, height: h), screens: [], pixelFormat: .init(depth: 24), allocator: nil)
    }

    func be(_ n: Int, _ bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: n >> (8 * (bytes - 1 - $0))) } }
    func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ kind: Int, _ body: [UInt8] = []) -> [UInt8] {
        [x, y, w, h].flatMap { be($0, 2) } + be(kind, 4) + body
    }
    /// zlib, uncompressed inside.
    func zlib(_ d: [UInt8]) -> [UInt8] {
        let n = [UInt8(d.count & 255), UInt8(d.count >> 8)]
        let z: [UInt8] = [0x78, 1, 0] + n + n.map { ~$0 } + d
        return be(z.count, 4) + z
    }

    static let raw = 0, rre = 2, hextile = 5, tight = 7, zlibKind = 6, zrle = 16, cursor = -239

    @discardableResult
    func receive(_ rects: [UInt8], on fb: VNCFramebuffer? = nil) async throws -> VNCFramebuffer {
        let fb = try fb ?? screen()
        let line = Line([0] + be(1, 2) + rects), vnc = vnc
        _ = try await VNCProtocol.FramebufferUpdate.receive(connection: line, framebuffer: fb, encodings: vnc.encodings, logger: vnc.logger)
        XCTAssertEqual(line.left.count, 0, "read to the end")
        return fb
    }

    /// Refused for what it says, not because the test ran out of bytes.
    func refused(_ what: String, _ rects: [UInt8]) async {
        do {
            try await receive(rects)
            XCTFail("took \(what)")
        } catch {
            XCTAssertEqual(Trouble.from(error, loginSent: false), .unreadable, "\(what): \(error)")
        }
    }

    func pixel(_ fb: VNCFramebuffer, _ x: Int, _ y: Int) -> [UInt8] {
        let row = fb.destinationProperties.bytesPerRow
        return (0..<3).map { fb.surfaceAddress.load(fromByteOffset: y * row + x * 4 + $0, as: UInt8.self) }
    }

    func testGoodPicturesStillDraw() async throws {
        let c: [UInt8] = [10, 20, 30], d: [UInt8] = [40, 50, 60]
        for (what, r) in [
            ("raw", rect(3, 4, 1, 1, Self.raw, c + [0])),
            ("zlib", rect(3, 4, 1, 1, Self.zlibKind, zlib(c + [0]))),
            ("rre", rect(3, 4, 5, 5, Self.rre, be(1, 4) + d + [0] + c + [0] + be(0, 2) + be(0, 2) + be(1, 2) + be(1, 2))),
            ("hextile", rect(3, 4, 5, 5, Self.hextile, [2 | 4 | 8] + d + [0] + c + [0] + [1, 0, 0])),
            ("zrle solid", rect(3, 4, 5, 5, Self.zrle, zlib([1] + c))),
            ("zrle palette", rect(3, 4, 3, 1, Self.zrle, zlib([3] + d + d + c + [0b10_00_01_00]))),
            ("tight", rect(3, 4, 1, 1, Self.tight, [0] + c.reversed())),
        ] {
            let fb = try await receive(r)
            XCTAssertEqual(pixel(fb, 3, 4), c, what)
        }
        // The longest a 100×100 ZRLE picture can be: a run for every pixel.
        let tiles = [(64, 64), (36, 64), (64, 36), (36, 36)]
        try await receive(rect(0, 0, 100, 100, Self.zrle, zlib(tiles.flatMap { w, h in [128] + Array(repeating: c + [0], count: w * h).joined() })))
    }

    func testAPictureThatEndsTooSoonIsRefused() async {
        await refused("empty", rect(0, 0, 64, 64, Self.zrle, zlib([])))
        await refused("raw tile", rect(0, 0, 64, 64, Self.zrle, zlib([0, 1, 2, 3])))
        await refused("run", rect(0, 0, 64, 64, Self.zrle, zlib([128, 1, 2, 3, 255])))
    }

    func testAColourThePaletteDoesntHaveIsRefused() async {
        await refused("colour 3 of 3", rect(0, 0, 1, 1, Self.zrle, zlib([3] + Array(repeating: 9, count: 9) + [0b11_00_00_00])))
    }

    func testPicturePartsAtTheLastPixelAreRead() async throws {
        let c: [UInt8] = [1, 2, 3]
        try await receive(rect(65500, 0, 35, 10, Self.zrle, zlib([1] + c)))
        try await receive(rect(0, 65500, 10, 35, Self.zrle, zlib([1] + c)))
        try await receive(rect(0, 0, 65535, 1, Self.hextile, Array(repeating: 0, count: 4096)))
        try await receive(rect(0, 0, 1, 65535, Self.hextile, Array(repeating: 0, count: 4096)))
    }

    func testPicturePartsPastTheLastPixelAreRefused() async {
        for k in [Self.raw, Self.rre, Self.hextile, Self.zlibKind, Self.zrle, Self.tight] {
            await refused("right \(k)", rect(65530, 0, 10, 1, k))
            await refused("bottom \(k)", rect(0, 65530, 1, 10, k))
            await refused("17 GB \(k)", rect(0, 0, 65535, 65535, k))
        }
        for (x, y) in [(65530, 0), (0, 65530)] {
            await refused("hextile part", rect(x, y, 5, 5, Self.hextile, [4 | 8, 0, 0, 0, 0, 1, 0xff, 0]))
            await refused("rre part", rect(x, y, 5, 5, Self.rre, be(1, 4) + be(0, 4) + be(0, 4) + be(60000, 2) + be(60000, 2) + be(1, 2) + be(1, 2)))
            let r = VNCProtocol.Rectangle(xPosition: UInt16(x), yPosition: UInt16(y), width: 5, height: 5, encodingType: 4)
            do {
                try await VNCProtocol.CoRREEncoding().decodeRectangle(r, framebuffer: screen(), connection: Line(be(1, 4) + be(0, 4) + be(0, 4) + [200, 200, 1, 1]), logger: vnc.logger)
                XCTFail("took a corre part")
            } catch { XCTAssertEqual(Trouble.from(error, loginSent: false), .unreadable) }
        }
    }

    /// Refused on the length alone: none of it is there to read.
    func testHugeLengthsAreRefusedBeforeTheyreRead() async {
        await refused("4 GB zrle", rect(0, 0, 64, 64, Self.zrle, be(0xffff_ffff, 4)))
        await refused("4 GB zlib", rect(0, 0, 64, 64, Self.zlibKind, be(0xffff_ffff, 4)))
        await refused("17 GB pointer", rect(0, 0, 65535, 65535, Self.cursor))
        do {
            _ = try await Line(be(0xffff_ffff, 4)).readString(encoding: .utf8)
            XCTFail("took a 4 GB name")
        } catch { XCTAssertEqual(Trouble.from(error, loginSent: false), .unreadable) }
    }

    func testAPictureThatUnpacksTooFarIsRefused() async {
        await refused("60 KB for one pixel", rect(0, 0, 1, 1, Self.zrle, zlib(Array(repeating: 0, count: 60_000))))
        // Stopped at the limit, not once it's all unpacked.
        let z = Data(zlib(Array(repeating: 0, count: 60_000)).dropFirst(4))
        XCTAssertEqual(try ZlibStream().decompressedData(compressedData: z, maximumLength: 60_000).count, 60_000)
        XCTAssertThrowsError(try ZlibStream().decompressedData(compressedData: z, maximumLength: 59_999))
    }

    func testImpossibleScreenSizesAreRefused() throws {
        for (w, h) in [(0, 0), (0, 100), (100, 0), (65535, 65535)] {
            XCTAssertThrowsError(try screen(UInt16(w), UInt16(h)), "\(w)×\(h)")
        }
        _ = try screen(6016 * 3, 3384)
    }

    func testAColourMapThatStartsPastItsEndIsEmpty() async throws {
        let fb = try screen()
        fb.updateColorMap(try await .receive(connection: Line([0] + be(5, 2) + be(1, 2) + be(0, 6)), logger: vnc.logger))
        XCTAssertEqual(fb.colorMap?.colorsCount, 0)
    }

    func testLoginNumbersThatCantWorkAreRefused() {
        typealias Mac = VNCProtocol.ARDAuthentication.DiffieHellmanKeyAgreement
        func mac(_ prime: Data) -> Mac? { Mac(prime: prime, generator: Data([0, 2]), peerKey: Data([3]), keyLength: prime.count) }
        XCTAssertNil(mac(Data(count: 16)), "a prime of 0")
        XCTAssertNil(mac(Data(count: 15) + [1]), "a prime of 1")
        XCTAssertNil(mac(Data(repeating: 0xfd, count: 513)), "minutes of work")
        XCTAssertNil(VNCProtocol.UltraVNCMSLogonIIAuthentication.DiffieHellmanKeyAgreement(generator: Data(count: 7) + [2], modulus: Data(count: 8), resp: Data(count: 7) + [2]))
    }
}
