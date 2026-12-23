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

    final class FakeClipboard: TextClipboard {
        var reads = 0, held: String?, refuses = false
        var hasText: Bool { held != nil }
        var text: String? {
            get { reads += 1; return refuses ? nil : held }
            set { held = newValue }
        }
    }

    var screen: Tool!, bridge: Tool!, session: Session!
    let clipboard = FakeClipboard()
    var phases: [Session.Phase] = []
    var copyPaste = false
    var saved: String?
    /// tools/test_bridge.py's node key (secret 1).
    static let node = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"
    var pin = KeyStore.Lookup.found(SessionTests.node)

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
        r.nodePin = { [unowned self] in MainActor.assumeIsolated { self.pin } }
        r.savePin = { [unowned self] n in MainActor.assumeIsolated { self.pin = .found(n); return true } }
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

    /// Streams FIPS Node was asked for: one per try.
    var streams: Int { bridge.count(#"ask {"v":1,"op":"stream""#) }
    var hellos: Int { bridge.count(#"ask {"v":2,"op":"hello""#) }
    var isLost: Bool { if case .lost = session.phase { true } else { false } }
    var isAskingAgain: Bool { if case .needsPassword = session.phase { true } else { false } }

    // MARK: The v1 stream route

    func testAStreamCarriesThePictureBetweenTwoHellos() async throws {
        try await rig()
        try await connect()
        try await until("a picture request") { self.screen.count("pixel format") == 1 }
        let asks = bridge.lines.filter { $0.hasPrefix("ask ") }
        XCTAssertEqual(asks.count, 3)
        XCTAssertEqual(hellos, 2)
        XCTAssertEqual([asks[1]], [#"ask {"v":1,"op":"stream","npub":"\#(Self.npub)","port":5900,"app":"FIPS VNC"}"#])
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

    // MARK: Is it FIPS Node?

    var isConfirming: Bool { if case .confirmNode = session.phase { true } else { false } }

    func connectAndFail(_ want: Trouble, password: String = "typed") async throws {
        session.connect(name: "Test", npub: Self.npub, user: "me", password: password, route: .fipsNodeStream)
        try await until("failed: \(want.message)") { self.session.phase == .failed(want) }
        XCTAssertEqual(screen.count("login"), 0, "no login left")
        XCTAssertNil(session.connection)
    }

    func testTheFirstTimeTheUserPastesTheNpub() async throws {
        pin = .missing
        clipboard.text = "something else"
        try await rig(["--ask-password"], dialLimit: 2)
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
        try await until("asked to compare") { self.session.phase == .confirmNode(Self.node) }
        try await Task.sleep(for: .seconds(3))
        XCTAssertTrue(isConfirming, "comparing has no time limit")
        XCTAssertEqual(streams, 0, "nothing is opened before the user compared")
        XCTAssertEqual(pin, .missing)
        session.pasteNodeNpub(" \n\(Self.node)\r\n")
        try await until("connected") { self.session.isConnected }
        XCTAssertEqual(pin, .found(Self.node))
        XCTAssertEqual(screen.count("login"), 1)
        XCTAssertEqual(clipboard.reads, 0, "only what the Paste button hands over")
    }

    func testAnNpubThatDoesntMatchIsNotRemembered() async throws {
        pin = .missing
        try await rig(["--ask-password"])
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
        try await until("asked to compare") { self.isConfirming }
        session.pasteNodeNpub(Self.npub)
        XCTAssertEqual(session.phase, .failed(NodeProof.different))
        XCTAssertEqual(pin, .missing)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(streams, 0)
        XCTAssertEqual(screen.count("client"), 0)
    }

    /// Nothing copied, or something else: say so and stay, so the user can go
    /// and copy it.
    func testSomethingElsePastedKeepsAsking() async throws {
        pin = .missing
        try await rig(["--ask-password"])
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
        try await until("asked to compare") { self.isConfirming }
        XCTAssertNil(session.pasteProblem)
        for t in [nil, "hunter2"] {
            session.pasteNodeNpub(t)
            XCTAssertTrue(isConfirming)
            XCTAssertNotNil(session.pasteProblem)
        }
        XCTAssertEqual(pin, .missing)
        XCTAssertEqual(streams, 0)
        session.pasteNodeNpub(Self.node)
        try await until("connected") { self.session.isConnected }
    }

    func testCancelWhileComparing() async throws {
        pin = .missing
        try await rig(["--ask-password"])
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
        try await until("asked to compare") { self.isConfirming }
        session.disconnect()
        session.pasteNodeNpub(Self.node)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(pin, .missing)
        XCTAssertEqual(streams, 0)
    }

    func testAnotherKeyGetsNoStreamAndIsNeverAccepted() async throws {
        try await rig(["--ask-password"])
        try await command("key 2")
        try await connectAndFail(NodeProof.changed)
        XCTAssertEqual(streams, 0)
        XCTAssertEqual(pin, .found(Self.node))
        XCTAssertFalse(phases.contains { if case .confirmNode = $0 { true } else { false } })
    }

    func testAnUnreadablePinIsNotAFirstTime() async throws {
        pin = .failed(errSecInteractionNotAllowed)
        try await rig(["--ask-password"])
        try await connectAndFail(NodeProof.unreadable)
        XCTAssertEqual(streams, 0)
    }

    func testAForgedSignatureGetsNoStream() async throws {
        try await rig(["--ask-password"])
        try await command("badsig")
        try await connectAndFail(NodeProof.unclear)
        XCTAssertEqual(streams, 0)
    }

    func testAnOldFipsNodeIsNamed() async throws {
        try await rig(["--ask-password"])
        try await command("nohello")
        try await connectAndFail(NodeProof.tooOld)
        XCTAssertEqual(streams, 0)
    }

    /// Someone else answers once the stream is open: the login stays here.
    func testAKeyThatChangesAfterTheStreamGetsNoLogin() async throws {
        try await rig(["--ask-password"])
        try await command("after key 2")
        try await connectAndFail(NodeProof.changed)
        XCTAssertEqual(streams, 1)
    }

    /// The same key in a new run: the stream may not be that node's.
    func testARestartAfterTheStreamGetsNoLogin() async throws {
        try await rig(["--ask-password"])
        try await command("after restart")
        try await connectAndFail(NodeProof.restarted)
        XCTAssertEqual(streams, 1)
    }

    func testAScreenWithoutALoginIsCheckedToo() async throws {
        try await rig()
        try await command("after key 2")
        try await connectAndFail(NodeProof.changed, password: "")
        XCTAssertFalse(phases.contains { if case .connected = $0 { true } else { false } })
    }

    /// The last check comes back good, but for a connection the user cancelled,
    /// with a new one up already.
    func testCancelDuringTheLastCheckSendsNoLogin() async throws {
        try await rig(["--ask-password"])
        try await command("after late 1.5")
        session.connect(name: "Test", npub: Self.npub, user: "me", password: "old", route: .fipsNodeStream)
        try await until("the last check") { self.hellos == 2 }
        session.disconnect()
        XCTAssertEqual(session.phase, .idle)
        try await connect(password: "new")
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(session.isConnected)
        XCTAssertEqual(screen.count("login"), 1, "only the new connection logged in")
    }

    func testAPasswordTypedAgainWaitsForTheCheckToo() async throws {
        try await rig(["--ask-password"])
        try await connect(password: "typed")
        try await command("drop")
        try await until("asked again") { self.isAskingAgain }
        try await command("key 2")
        session.submit(password: "typed")
        try await until("lost") { self.session.phase == .lost(NodeProof.changed) }
        XCTAssertEqual(screen.count("login"), 1)
    }

    /// The Mac app's route asks for the same proof before it looks anything up.
    func testTheMacsOwnRouteChecksTheKeyToo() async throws {
        try await rig()
        try await command("key 2")
        session.connect(name: "Test", npub: Self.npub, user: "", password: "", route: .fipsNode)
        try await until("failed") { self.session.phase == .failed(NodeProof.changed) }
        XCTAssertEqual(bridge.count("ask "), 1)
    }

    // MARK: Reconnect

    func testADropComesBackOverANewStream() async throws {
        try await rig()
        try await connect()
        try await command("drop")
        try await until("a second stream") { self.bridge.count("stream open") == 2 }
        try await until("connected again") { self.session.isConnected }
        XCTAssertTrue(phases.contains(.reconnecting(n: 1, of: 5)))
        XCTAssertEqual(streams, 2, "every try asks FIPS Node for a new, checked route")
    }

    func testTriesAreLimitedAndTheUserCanStartAgain() async throws {
        try await rig()
        try await connect()
        try await command("refuse not_connected")
        try await command("drop")
        try await until("lost") { self.isLost }
        XCTAssertEqual(streams, 1 + Reconnect.limit)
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
        XCTAssertEqual(streams, 1, "nothing dials after Cancel")
    }

    func testCancelWinsWhileATryIsDialing() async throws {
        saved = "typed"
        try await rig(["--ask-password"], pace: 0)
        try await connect(password: "typed")
        try await command("mute")   // the try hangs on FIPS Node
        try await command("drop")
        try await until("a try in flight") { self.hellos == 3 }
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

    /// Tron L1: every key of this login starts with zero bytes.
    func testAMacLoginWithShortKeysArrives() async throws {
        try await rig(["--ask-mac-login"])
        try await connect(password: "typed")
        XCTAssertEqual(screen.lines.filter { $0.hasPrefix("login") }, ["login ['me', 'typed']"])
    }

    // MARK: A hostile Mac (HostileMacTests has the rest)

    /// The picture part after the first picture ends too soon, or the screen
    /// shrinks to nothing: say so, and don't dial again.
    func testAPictureThatMakesNoSenseEndsTheSession() async throws {
        saved = "typed"
        for bytes in ["00000001" + "0000000000400040" + "00000010" + "00000008" + "780100010" + "0feff00",
                      "00000001" + "0000000000000000" + "ffffff21"] {
            try await rig(["--ask-password", "--then", bytes])
            session.connect(name: "Test", npub: Self.npub, user: "me", password: "typed", route: .fipsNodeStream)
            try await until("ended") { self.session.phase == .lost(.unreadable) || self.session.phase == .failed(.unreadable) }
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(streams, 1)
            XCTAssertNil(session.connection)
            try await tearDown()
        }
    }

    func testAScreenOfNoSizeIsRefused() async throws {
        try await rig(["--size", "0x0"])
        session.connect(name: "Test", npub: Self.npub, user: "", password: "", route: .fipsNodeStream)
        try await until("failed") { self.session.phase == .failed(.unreadable) }
    }

    // MARK: Phone lock and network changes

    func testADropInTheBackgroundWaitsForTheApp() async throws {
        try await rig()
        try await connect()
        session.setActive(false)
        try await command("drop")
        try await until("reconnecting") { self.session.phase == .reconnecting(n: 1, of: 5) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(streams, 1, "no tries are spent while iOS has the app stopped")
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
        XCTAssertEqual(streams, 1)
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
        // With a login, as a Mac has: text from a screen without one is
        // dropped until FIPS Node proved itself.
        try await rig(["--ask-password", "--copy", "café"])
        clipboard.text = "mine"
        try await connect(password: "typed")
        try await until("the Mac's text") { self.clipboard.text == "café" }
        clipboard.text = "it’s"
        session.sendClipboard()
        XCTAssertTrue(session.notice?.hasPrefix("Not sent") == true)
        clipboard.text = "hello é"
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(screen.count("clipboard"), 0, "nothing leaves by itself")
        clipboard.refuses = true
        session.sendClipboard()
        XCTAssertEqual(session.notice, "Paste wasn't allowed, so nothing was sent.")
        XCTAssertEqual(screen.count("clipboard"), 0)
        clipboard.refuses = false
        session.sendClipboard()
        try await until("the text on the Mac") { self.screen.count("clipboard") == 1 }
        XCTAssertTrue(screen.lines.contains(#"clipboard 'hello \xe9'"#))
    }
}
