import XCTest

/// Whole sessions: Session -> tools/test_bridge.py -> tools/test_screen.py,
/// all on 127.0.0.1. Never FIPS Node itself, never a real Mac.
@MainActor
final class SessionTests: XCTestCase {
    static let npub = "npub1lqycjfwp2qwww7lhjsc4w3xnvzup2w8vy25wt56w0egm7ga5vv9sluz3wc"

    /// A tool from tools/, its output lines and its stdin.
    final class Tool {
        let p = Process(), input = Pipe(), output = Pipe()
        private let lock = NSLock()
        private var text = ""
        init(_ name: String, _ args: [String]) throws {
            let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "tools")
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [tools.appending(path: name).path] + args
            p.standardInput = input
            p.standardOutput = output
            output.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                guard let self, !d.isEmpty else { h.readabilityHandler = nil; return }
                self.lock.lock(); self.text += String(decoding: d, as: UTF8.self); self.lock.unlock()
            }
            try p.run()
        }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return text.split(separator: "\n").map(String.init) }
        func count(_ prefix: String) -> Int { lines.filter { $0.hasPrefix(prefix) }.count }
        func stop() { if p.isRunning { p.terminate(); p.waitUntilExit() } }
    }

    final class FakeClipboard: TextClipboard { var text: String? }

    var screen: Tool!, bridge: Tool!, session: Session!
    let clipboard = FakeClipboard()
    var phases: [Session.Phase] = []
    var copyPaste = false
    var saved: String?

    override func tearDown() async throws {
        session?.disconnect()
        bridge?.stop()
        screen?.stop()
    }

    func rig(_ screenArgs: [String] = [], pace: Double = 0.05, dialLimit: TimeInterval = 20, probeLimit: TimeInterval = 1) async throws {
        screen = try Tool("test_screen.py", ["0"] + screenArgs)
        try await until("screen up") { self.screen.count("test screen on") == 1 }
        let port = try XCTUnwrap(screen.lines[0].firstMatch(of: #/\]:(\d+)/#)).1
        bridge = try Tool("test_bridge.py", ["--to", String(port)])
        try await until("bridge up") { self.bridge.count("bridge on") == 1 }
        var r = Session.Rig()
        r.bridge = try XCTUnwrap(UInt16(bridge.lines[0].split(separator: " ")[2]))
        r.pace = pace
        r.dialLimit = dialLimit
        r.probeLimit = probeLimit
        r.saved = { [unowned self] _ in MainActor.assumeIsolated { self.saved } }
        r.copyPaste = { [unowned self] in MainActor.assumeIsolated { self.copyPaste } }
        r.clipboard = clipboard
        session = Session(rig: r)
        session.onPhase = { [unowned self] in self.phases.append($0) }
    }

    func until(_ what: String, _ seconds: Double = 15, _ ok: @escaping @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end {
                XCTFail("never: \(what); phases \(phases); bridge \(bridge?.lines ?? []); screen \(screen?.lines ?? [])")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func command(_ c: String) async throws {
        let n = bridge.count("did \(c)")
        bridge.input.fileHandleForWriting.write(Data("\(c)\n".utf8))
        try await until("bridge did \(c)") { self.bridge.count("did \(c)") == n + 1 }
    }

    func connect(password: String = "") async throws {
        session.connect(name: "Test", npub: Self.npub, user: "me", password: password, route: .fipsNodeStream)
        try await until("connected") { self.session.isConnected }
    }

    var isLost: Bool { if case .lost = session.phase { true } else { false } }
    var isAskingAgain: Bool { if case .needsPassword = session.phase { true } else { false } }

    // MARK: The v1 stream route

    func testAStreamCarriesThePictureAndOnlyV1IsAsked() async throws {
        try await rig()
        try await connect()
        try await until("a picture request") { self.screen.count("pixel format") == 1 }
        let asks = bridge.lines.filter { $0.hasPrefix("ask ") }
        XCTAssertEqual(asks, [#"ask {"v":1,"op":"stream","npub":"\#(Self.npub)","port":5900,"app":"FIPS VNC"}"#])
    }

    func testAWrongProofSendsNothing() async throws {
        try await rig(["--ask-password"])
        try await command("badproof")
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
        try await until("failed") { if case .failed = self.session.phase { true } else { false } }
        XCTAssertEqual(screen.count("login"), 0)
        XCTAssertNil(session.connection)
    }

    func testASilentMacNamesNoStep() async throws {
        try await rig()
        screen.stop()
        session.connect(name: "Test", npub: Self.npub, user: "", password: "", route: .fipsNodeStream)
        try await until("failed") { self.session.phase == .failed(.silentMac) }
    }

    func testFipsNodeOffNamesThatStep() async throws {
        try await rig()
        try await command("mute")
        session.connect(name: "Test", npub: Self.npub, user: "", password: "", route: .fipsNodeStream)
        try await until("failed") { self.session.phase == .failed(StreamHop.notOn) }
    }

    // MARK: Reconnect

    func testADropComesBackOverANewStream() async throws {
        try await rig()
        try await connect()
        try await command("drop")
        try await until("a second stream") { self.bridge.count("stream open") == 2 }
        try await until("connected again") { self.session.isConnected }
        XCTAssertTrue(phases.contains(.reconnecting(n: 1, of: 5)))
        XCTAssertEqual(bridge.count("ask "), 2, "every try asks FIPS Node for a new, checked route")
    }

    func testTriesAreLimitedAndTheUserCanStartAgain() async throws {
        try await rig()
        try await connect()
        try await command("refuse not_connected")
        try await command("drop")
        try await until("lost") { self.isLost }
        XCTAssertEqual(bridge.count("ask "), 1 + Reconnect.limit)
        XCTAssertNotNil(session.framebuffer, "the last picture stays while the user decides")
        try await command("refuse ok")
        session.reconnect()
        try await until("connected again") { self.session.isConnected }
    }

    func testCancelWinsWhileWaitingForATry() async throws {
        try await rig(pace: 1)
        try await connect()
        try await command("drop")
        try await until("reconnecting") { self.session.phase == .reconnecting(n: 1, of: 5) }
        session.disconnect()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(session.phase, .closed)
        XCTAssertNil(session.framebuffer)
        XCTAssertEqual(bridge.count("ask "), 1, "nothing dials after Cancel")
    }

    func testCancelWinsWhileATryIsDialing() async throws {
        saved = "typed"
        try await rig(["--ask-password"], pace: 0)
        try await connect(password: "typed")
        try await command("mute")   // the try hangs on FIPS Node
        try await command("drop")
        try await until("a try in flight") { self.bridge.count("ask ") == 2 }
        session.disconnect()
        try await command("unmute")
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(screen.count("login"), 1, "no login after Cancel")
    }

    func testWithoutASavedPasswordTheUserIsAskedAgain() async throws {
        try await rig(["--ask-password"])
        try await connect(password: "typed")
        try await command("drop")
        try await until("asked again") { self.isAskingAgain }
        XCTAssertEqual(screen.count("login"), 1, "the typed password was not kept")
        session.submit(password: "typed")
        try await until("connected again") { self.session.isConnected }
        let logins = screen.lines.filter { $0.hasPrefix("login") }
        XCTAssertEqual(logins.count, 2)
        XCTAssertEqual(logins[0], logins[1])
    }

    func testCancelAtThePasswordPrompt() async throws {
        try await rig(["--ask-password"])
        try await connect(password: "typed")
        try await command("drop")
        try await until("asked again") { self.isAskingAgain }
        session.disconnect()
        session.submit(password: "typed")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(session.phase, .closed)
        XCTAssertEqual(screen.count("login"), 1)
    }

    func testARouteThatDiedAtThePromptGetsNoLogin() async throws {
        try await rig(["--ask-password"])
        try await connect(password: "typed")
        try await command("drop")
        try await until("asked again") { self.isAskingAgain }
        try await command("drop")
        try await until("lost, not redialed at nobody") { self.isLost }
        session.submit(password: "typed")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(screen.count("login"), 1)
    }

    func testASavedPasswordIsUsedByItself() async throws {
        saved = "typed"
        try await rig(["--ask-password"])
        try await connect(password: "typed")
        try await command("drop")
        try await until("connected again") { self.screen.count("login") == 2 && self.session.isConnected }
        XCTAssertFalse(phases.contains(.needsPassword("VNC password")))
    }

    func testARefusedLoginIsNeverRepeated() async throws {
        try await rig(["--ask-password", "--refuse-login"])
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "wrong", route: .fipsNodeStream)
        try await until("failed") { if case .failed(let t) = self.session.phase { t.step == .login } else { false } }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(screen.count("login"), 1)
    }

    // MARK: Phone lock and network changes

    func testADropInTheBackgroundWaitsForTheApp() async throws {
        try await rig()
        try await connect()
        session.setActive(false)
        try await command("drop")
        try await until("reconnecting") { self.session.phase == .reconnecting(n: 1, of: 5) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(bridge.count("ask "), 1, "no tries are spent while iOS has the app stopped")
        session.setActive(true)
        try await until("connected again") { self.session.isConnected }
    }

    func testADeadLineIsFoundOnReturn() async throws {
        try await rig()
        try await connect()
        session.setActive(false)
        try await command("freeze")
        session.setActive(true)
        try await until("a new stream") { self.bridge.count("stream open") == 2 }
        try await until("connected again") { self.session.isConnected }
    }

    func testALiveLineSurvivesTheCheck() async throws {
        try await rig()
        try await connect()
        session.probe()
        try await until("asked for a pixel") { self.screen.count("liveness") == 1 }
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(session.isConnected)
        XCTAssertEqual(bridge.count("ask "), 1)
    }

    func testAMacThatNeverAnswersIsGivenUp() async throws {
        try await rig(dialLimit: 1)
        kill(screen.p.processIdentifier, SIGSTOP)
        defer { kill(screen.p.processIdentifier, SIGCONT) }
        session.connect(name: "Test", npub: Self.npub, user: "", password: "", route: .fipsNodeStream)
        try await until("failed") { self.session.phase == .failed(.tooSlow) }
        XCTAssertNil(session.connection)
    }

    // MARK: Copy and paste

    func testCopyPasteOffMovesNothing() async throws {
        try await rig(["--copy", "from the mac"])
        clipboard.text = "mine"
        try await connect()
        try await Task.sleep(for: .seconds(1))
        session.sendClipboard()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(clipboard.text, "mine")
        XCTAssertEqual(screen.count("clipboard"), 0)
    }

    func testCopyPasteOnMovesTextBothWaysAndSendsOnlyWhenAsked() async throws {
        copyPaste = true
        try await rig(["--copy", "café"])
        clipboard.text = "mine"
        try await connect()
        try await until("the Mac's text") { self.clipboard.text == "café" }
        clipboard.text = "it’s"
        session.sendClipboard()
        XCTAssertTrue(session.notice?.hasPrefix("Not sent") == true)
        clipboard.text = "hello é"
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(screen.count("clipboard"), 0, "nothing leaves by itself")
        session.sendClipboard()
        try await until("the text on the Mac") { self.screen.count("clipboard") == 1 }
        XCTAssertTrue(screen.lines.contains(#"clipboard 'hello \xe9'"#))
    }
}
