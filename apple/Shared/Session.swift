import Foundation
import Network
import RoyalVNCKit

/// Where framebuffer changes go: the platform's screen view.
@MainActor
protocol FrameSink: AnyObject {
    func framebufferDidResize(_ fb: VNCFramebuffer)
    func framebufferDidUpdate(_ fb: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16)
    func cursorDidUpdate(_ cursor: VNCCursor)
}

/// One screen-sharing session: a route to the Mac's port 5900 through FIPS
/// Node on this device (the app has no node of its own) and a RoyalVNCKit
/// connection over it. A session that was up and drops is dialed again a few
/// times (`Reconnect`), each time over a new, freshly checked route.
@MainActor
final class Session: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, starting, dialing, asking(String), connected(String)
        /// First time: the user pastes the npub FIPS Node shows. It must be this one.
        case confirmNode(String)
        /// Never got a picture.
        case failed(Trouble)
        /// Was up; waiting for (or making) try `n` of `of`.
        case reconnecting(n: Int, of: Int)
        /// Was up; the Mac is there again and wants its login typed.
        case needsPassword(String)
        /// Was up; no more tries by itself.
        case lost(Trouble)
        case closed
    }
    enum Route: String {
        /// FIPS Node's tunnel, dialed through the kernel (the Mac): RouteGuard.
        case fipsNode
        /// FIPS Node's bridge `stream` (iPhone, iPad): never the kernel's routing.
        case fipsNodeStream

        /// The FIPS Node route on this platform.
        static var platform: Route {
            #if os(iOS)
            .fipsNodeStream
            #else
            .fipsNode
            #endif
        }
    }

    /// What tests swap for stand-ins.
    struct Rig {
        var bridge = StreamHop.bridgePort
        /// Multiplies the waits between tries.
        var pace = 1.0
        /// The longest a dial may take, up to the picture or a login prompt.
        var dialLimit: TimeInterval = 40
        /// How long a probed Mac has to answer. Longer than a slow full screen
        /// already on its way.
        var probeLimit: TimeInterval = 15
        /// A saved password. Read each time it's needed, never held.
        var saved: (String) -> String? = { KeyStore.read($0, service: KeyStore.passwordService) }
        /// The FIPS Node key the user pasted.
        var nodePin: () -> KeyStore.Lookup = { NodePin.read() }
        var savePin: (String) -> Bool = { NodePin.save($0) }
        var copyPaste: () -> Bool = { CopyPaste.isOn }
        var clipboard: TextClipboard?
    }

    @Published private(set) var phase: Phase = .idle
    /// The last picture. Kept while reconnecting, so the user stays on it.
    @Published private(set) var framebuffer: VNCFramebuffer?
    @Published private(set) var macName = ""
    /// One line about the last copy or paste.
    @Published var notice: String?
    /// Why the last paste on the compare screen wasn't an npub.
    @Published private(set) var pasteProblem: String?
    weak var sink: FrameSink?
    var onPhase: ((Phase) -> Void)?

    private struct Target {
        let npub: String, user: String, route: Route
    }
    private var target: Target?
    private let rig: Rig
    private let clipboard: TextClipboard

    /// Typed for the dial in flight only; gone once handed over or the dial ends.
    private var password = ""
    private(set) var connection: VNCConnection?
    /// The FIPS Node stream route's loopback port, closed the same way (Tron M1).
    private var streamForward: StreamHop.Forward?
    /// FIPS Node route only: re-run before the login leaves (audit S3).
    private var routeCheck: (() throws -> Void)?
    /// Who answered as FIPS Node before this attempt's route was opened, and
    /// whether it was still the same node just before anything typed could leave.
    private var nodeHello: NodeProof.Hello?
    private var nodeProven = false
    /// The dial in flight; Cancel retires it before it can log in.
    private var dial = DialGate()

    private var tries = Reconnect()
    private var upSince: Date?
    /// This attempt handed over a login and has no picture yet.
    private var loginSent = false
    /// The Mac refused the saved password: ask instead of sending it again.
    private var savedRefused = false
    /// The Mac's open login prompt, waiting for the user.
    private var prompt: (requiresUser: Bool, answer: ((any VNCCredential)?) -> Void)?
    /// False while the app is in the background, where iOS stops it.
    private var active = true
    /// A try came due in the background; it runs when the app is back.
    private var parked = false
    private var probing: UInt64?
    private var probes: UInt64 = 0
    private var pathMonitor: NWPathMonitor?
    private var lastPath: [String]?

    init(rig: Rig = Rig()) {
        self.rig = rig
        clipboard = rig.clipboard ?? SystemClipboard()
    }

    override convenience init() { self.init(rig: Rig()) }

    var isBusy: Bool {
        switch phase {
        case .starting, .dialing, .asking, .confirmNode, .reconnecting, .needsPassword: true
        default: false
        }
    }

    var isConnected: Bool { if case .connected = phase { true } else { false } }

    private func set(_ p: Phase) {
        phase = p
        onPhase?(p)
    }

    // MARK: Dialing

    func connect(name: String, npub: String, user: String, password: String, route: Route = .platform) {
        guard !isBusy, connection == nil else { return }
        macName = name
        framebuffer = nil
        notice = nil
        target = Target(npub: npub, user: user, route: route)
        tries = Reconnect()
        savedRefused = false
        start(password: password)
    }

    /// The user asks for another round after the tries ran out.
    func reconnect() {
        guard case .lost = phase, target != nil else { return }
        tries = Reconnect()
        redial()
    }

    /// Dial again, with the saved password if there is one. Without one the
    /// Mac's own prompt asks the user; nothing typed is kept for this.
    private func redial() {
        guard let target else { return }
        start(password: savedRefused ? "" : rig.saved(target.npub) ?? "")
    }

    private func start(password: String) {
        guard let target else { return }
        self.password = password
        routeCheck = nil
        nodeHello = nil
        nodeProven = false
        loginSent = false
        upSince = nil
        if framebuffer == nil { set(.starting) } else { set(.reconnecting(n: max(tries.used, 1), of: Reconnect.limit)) }
        let ticket = dial.begin()
        let bridge = rig.bridge
        watch(ticket)
        Task.detached { [weak self] in
            do {
                let hello = try NodeProof.hello(bridge: bridge)
                guard try await self?.knows(hello, ticket) == true else { return }
                let host: String
                let port: UInt16
                switch target.route {
                case .fipsNode:
                    guard case .on(let npub, let own) = FipsNodeRoute.state(bridge: bridge) else { throw StreamHop.notOn }
                    guard npub == hello.node else { throw NodeProof.changed }
                    await self?.dialing(ticket)
                    host = try FipsNodeRoute.prepare(npub: target.npub)
                    port = 5900
                    let check = { try RouteGuard.check(to: host, own: own) }
                    try check()
                    await self?.setRouteCheck(check, ticket)
                case .fipsNodeStream:
                    await self?.dialing(ticket)
                    let offer = try StreamHop.ask(npub: target.npub, port: 5900, bridge: bridge)
                    let fd = try StreamHop.open(offer)
                    host = "127.0.0.1"
                    let fwd = try StreamHop.forward(fd)
                    port = fwd.port
                    await self?.setStreamForward(fwd, ticket)
                }
                await self?.open(host: host, port: port, ticket)
            } catch {
                await self?.dialFailed(error, ticket)
            }
        }
    }

    // MARK: Is it FIPS Node?

    /// Whether the dial may go on with the node that answered: only the one
    /// the user compared. The first time, stop here and ask.
    private func knows(_ h: NodeProof.Hello, _ t: UInt64) throws -> Bool {
        guard dial.admits(t) else { return false }
        switch rig.nodePin() {
        case .found(h.node):
            nodeHello = h
            return true
        case .found: throw NodeProof.changed
        case .failed: throw NodeProof.unreadable   // never taken for a first time
        case .missing:
            guard framebuffer == nil else { throw NodeProof.forgotten }
            _ = dial.renew()   // the user may take their time
            pasteProblem = nil
            set(.confirmNode(h.node))
            return false
        }
    }

    /// The user tapped the system's Paste button, which handed over this text:
    /// compare the npub they copied in FIPS Node with the one that answered.
    func pasteNodeNpub(_ text: String?) {
        guard case .confirmNode(let npub) = phase else { return }
        switch NodeProof.pasted(text, is: npub) {
        case .same: break
        case .different: return drop(NodeProof.different)
        case .notAnNpub(let why): pasteProblem = why; return
        }
        guard rig.savePin(npub) else { return drop(NodeProof.unsaved) }
        start(password: password)   // from the top, with that key only
    }

    /// Just before a login (or, without one, before keys and clicks): the same
    /// node, still in the same run, so the route in between came from it.
    /// The caller checks afterwards that this attempt is still the current one.
    private func proveNode() async throws {
        guard let first = nodeHello else { throw NodeProof.unclear }
        let bridge = rig.bridge
        let now = try await Task.detached { try NodeProof.hello(bridge: bridge) }.value
        guard now.node == first.node else { throw NodeProof.changed }
        guard now.run == first.run else { throw NodeProof.restarted }
    }

    /// Give up on a dial that hangs. A login prompt the user is typing into
    /// doesn't count.
    private func watch(_ t: UInt64) {
        Task { [weak self, limit = rig.dialLimit] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, self.dial.admits(t), !self.isConnected, self.prompt == nil else { return }
            self.drop(self.loginSent ? Trouble.from(VNCError.ConnectionError.closed, loginSent: true) : .tooSlow)
        }
    }

    // A cancelled dial's late results are dropped, and anything it opened is closed.
    private func dialing(_ t: UInt64) { if dial.admits(t), framebuffer == nil { set(.dialing) } }
    private func setStreamForward(_ f: StreamHop.Forward, _ t: UInt64) {
        guard dial.admits(t) else { return f.cancel() }
        streamForward = f
        f.onFarEnd { [weak self, weak f] in
            Task { @MainActor in
                // Only at the prompt; otherwise RoyalVNCKit reads to the end and says why.
                guard let self, let f, f === self.streamForward, self.prompt != nil else { return }
                self.drop(.lost)
            }
        }
    }
    private func setRouteCheck(_ c: @escaping () throws -> Void, _ t: UInt64) { if dial.admits(t) { routeCheck = c } }
    private func dialFailed(_ error: Error, _ t: UInt64) {
        guard dial.admits(t) else { return }
        drop(Trouble.from(error, loginSent: false))
    }

    /// Audit S3 at the moments anything typed could leave: a session with no
    /// check on record is refused, never waved through (Tron L1). A stream
    /// must be this attempt's own, proven and still open.
    private func checkRoute() throws {
        switch target?.route {
        case .fipsNode:
            guard let c = routeCheck else { throw RouteGuard.Refusal.noRoute }
            try c()
        case .fipsNodeStream:
            guard streamForward?.isOpen == true else { throw Trouble.lost }
        case nil:
            throw RouteGuard.Refusal.noRoute
        }
    }

    private func open(host: String, port: UInt16, _ t: UInt64) {
        guard dial.admits(t) else { return }   // Cancel tapped while dialing
        let settings = VNCConnection.Settings(isDebugLoggingEnabled: false,
                                              hostname: host,
                                              port: port,
                                              isShared: true,
                                              isScalingEnabled: true,
                                              useDisplayLink: false,
                                              inputMode: .forwardKeyboardShortcutsIfNotInUseLocally,
                                              // The library would send every copy by itself, at
                                              // connect too. The app does copy and paste (CopyPaste).
                                              isClipboardRedirectionEnabled: false,
                                              colorDepth: .depth24Bit,
                                              frameEncodings: .default)
        let c = VNCConnection(settings: settings)
        c.delegate = self
        c.serverCutTextHandler = { [weak self, weak c] text in
            Task { @MainActor in
                guard let self, let c, c === self.connection else { return }
                self.macCopied(text)
            }
        }
        connection = c
        c.connect()
    }

    // MARK: Ending

    /// The user is done: Cancel, Disconnect or Close. Wins over everything in
    /// flight; nothing dials again.
    func disconnect() {
        guard target != nil else { return }
        let wasUp = framebuffer != nil
        tearDown()
        target = nil
        framebuffer = nil
        notice = nil
        set(wasUp ? .closed : .idle)
    }

    /// Close everything this attempt opened. Late events from it are ignored:
    /// its ticket and its connection are no longer the current ones.
    private func tearDown() {
        dial.cancel()
        password = ""
        parked = false
        probing = nil
        let p = prompt, c = connection
        prompt = nil
        connection = nil
        p?.answer(nil)
        c?.disconnect()
        streamForward?.cancel()
        streamForward = nil
        routeCheck = nil
        nodeHello = nil
        nodeProven = false
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// The attempt or the session ended by itself.
    private func drop(_ trouble: Trouble) {
        let wasPrompting = prompt != nil
        let wasUp = framebuffer != nil
        if let upSince { tries.dropped(after: Date().timeIntervalSince(upSince)) }
        upSince = nil
        loginSent = false
        tearDown()
        if trouble.loginRefused { savedRefused = true }
        guard wasUp else { return set(.failed(trouble)) }
        // The Mac hung up on an unanswered prompt: nobody is typing.
        guard trouble.retry, !wasPrompting else { return set(.lost(trouble)) }
        guard active else {   // iOS cut it in the background: not a try
            parked = true
            _ = dial.begin()
            return set(.reconnecting(n: max(tries.used, 1), of: Reconnect.limit))
        }
        guard let wait = tries.next() else { return set(.lost(trouble)) }
        set(.reconnecting(n: tries.used, of: Reconnect.limit))
        let ticket = dial.begin()
        Task { [weak self, pace = rig.pace] in
            try? await Task.sleep(for: .seconds(wait * pace))
            guard let self, self.dial.admits(ticket) else { return }   // cancelled
            if self.active { self.redial() } else { self.parked = true }
        }
    }

    // MARK: Phone lock and network changes

    /// The app went to or came back from the background (phone lock too).
    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        guard on else { return }
        if parked {
            parked = false
            redial()
        } else {
            probe()
        }
    }

    /// Is the Mac still there? After a lock or a network change a dead line can
    /// look open for a long time, so ask for one pixel and wait.
    func probe() {
        guard isConnected, probing == nil, let c = connection else { return }
        probes &+= 1
        let id = probes
        probing = id
        c.requestLivenessUpdate()
        Task { [weak self, limit = rig.probeLimit] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, self.probing == id, self.connection === c else { return }
            self.probing = nil
            // Back in the background: iOS may have held the answer.
            if self.active { self.drop(.lost) }
        }
    }

    private func watchPath() {
        let m = NWPathMonitor()
        lastPath = nil
        m.pathUpdateHandler = { [weak self, weak m] path in
            let now = ["\(path.status)"] + path.availableInterfaces.map(\.name)
            Task { @MainActor in
                guard let self, let m, m === self.pathMonitor else { return }
                // The first report is the network the session came up on.
                if let last = self.lastPath, last != now { self.probe() }
                self.lastPath = now
            }
        }
        pathMonitor = m
        m.start(queue: DispatchQueue(label: "fipsvnc.path"))
    }

    // MARK: Login

    /// The user typed the password a reconnect needs.
    func submit(password: String) {
        guard let p = prompt, !password.isEmpty else { return }
        // The prompt may have been open a while: the route is checked again now.
        do { try checkRoute() } catch { return drop(Trouble.from(error, loginSent: false)) }
        prompt = nil
        set(.asking("login"))
        watch(dial.renew())
        proveThenHand(password, requiresUser: p.requiresUser, to: p.answer)
    }

    /// The only way a login leaves: FIPS Node proves itself once more, then the
    /// route is checked again, with nothing in between.
    private func proveThenHand(_ password: String, requiresUser: Bool, to answer: @escaping ((any VNCCredential)?) -> Void) {
        let c = connection
        Task {
            do {
                try await proveNode()
                guard let c, c === connection else { return answer(nil) }   // cancelled
                try checkRoute()
            } catch {
                answer(nil)
                if let c, c === connection { drop(Trouble.from(error, loginSent: false)) }
                return
            }
            nodeProven = true
            hand(password, requiresUser: requiresUser, to: answer)
        }
    }

    private func hand(_ password: String, requiresUser: Bool, to answer: ((any VNCCredential)?) -> Void) {
        loginSent = true
        answer(requiresUser ? VNCUsernamePasswordCredential(username: target?.user ?? "", password: password)
                            : VNCPasswordCredential(password: password))
    }

    // MARK: Copy and paste

    private func macCopied(_ text: String) {
        guard isConnected, let t = CopyPaste.incoming(text, on: rig.copyPaste()) else { return }
        clipboard.text = t
        notice = "Copied from the Mac."
    }

    /// Send this device's clipboard to the Mac, once, because the user asked.
    func sendClipboard() {
        guard isConnected, rig.copyPaste(), let c = connection else { return }
        let text = clipboard.text
        if text == nil, clipboard.hasText { return notice = "Paste wasn't allowed, so nothing was sent." }
        switch CopyPaste.outgoing(text) {
        case .refused(let why): notice = why
        case .text(let t): notice = c.sendClipboardText(t) ? "Sent to the Mac's clipboard. Paste there with ⌘V." : "Not sent."
        }
    }
}

extension Session: VNCConnectionDelegate {
    // Events come on the library's queues. One from an earlier connection must
    // never touch this one (Tron L1), so each checks it's still the current one.

    nonisolated func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let error = connectionState.error
        Task { @MainActor in
            guard status == .disconnected, connection === self.connection else { return }
            self.drop(Trouble.from(error, loginSent: self.loginSent))
        }
    }

    nonisolated func connection(_ connection: VNCConnection, credentialFor authenticationType: VNCAuthenticationType,
                                completion: @escaping ((any VNCCredential)?) -> Void) {
        let kind: String
        switch authenticationType {
        case .appleRemoteDesktop: kind = "Mac login"
        case .vnc: kind = "VNC password"
        case .ultraVNCMSLogonII: kind = "UltraVNC login"
        @unknown default: kind = "login"
        }
        Task { @MainActor in
            guard connection === self.connection else { return completion(nil) }
            // Audit S3: the route may have changed since the dial; check again
            // at the moment the login would leave this device.
            do { try self.checkRoute() } catch {
                completion(nil)
                return self.drop(Trouble.from(error, loginSent: false))
            }
            let password = self.password
            self.password = ""
            if !password.isEmpty {
                if self.framebuffer == nil { self.set(.asking(kind)) }
                self.proveThenHand(password, requiresUser: authenticationType.requiresUsername, to: completion)
            } else if self.framebuffer != nil {
                self.prompt = (authenticationType.requiresUsername, completion)
                self.set(.needsPassword(kind))
                // It may have ended just before the prompt was up.
                if self.target?.route == .fipsNodeStream, self.streamForward?.isOpen != true { self.drop(.lost) }
            } else {
                completion(nil)
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in
            guard connection === self.connection else { return }
            // A no-login server never asks for credentials; check before keys
            // and clicks can flow (Tron L2).
            do {
                if !self.nodeProven {
                    try await self.proveNode()
                    guard connection === self.connection else { return }
                    self.nodeProven = true
                }
                try self.checkRoute()
            } catch {
                guard connection === self.connection else { return }
                return self.drop(Trouble.from(error, loginSent: self.loginSent))
            }
            self.password = ""
            self.loginSent = false
            self.upSince = Date()
            self.framebuffer = framebuffer
            self.set(.connected("\(Int(framebuffer.size.width))×\(Int(framebuffer.size.height))"))
            self.watchPath()
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in
            guard connection === self.connection else { return }
            self.framebuffer = framebuffer
            self.sink?.framebufferDidResize(framebuffer)
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer,
                                x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        Task { @MainActor in
            guard connection === self.connection else { return }
            self.probing = nil   // the Mac is there
            self.sink?.framebufferDidUpdate(framebuffer, x: x, y: y, width: width, height: height)
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        Task { @MainActor in
            guard connection === self.connection else { return }
            self.sink?.cursorDidUpdate(cursor)
        }
    }
}

extension Session.Phase {
    /// One line for the user.
    var line: String {
        switch self {
        case .idle: ""
        case .starting: "Checking FIPS Node…"
        case .dialing: "Dialing the Mac through FIPS Node…"
        case .confirmNode: "Paste FIPS Node's npub to go on."
        case .asking(let k): "The Mac asked for its \(k)."
        case .connected(let s): "Connected, \(s)"
        case .failed(let t), .lost(let t): t.message
        case .reconnecting(let n, let of): "Reconnecting (try \(n) of \(of))…"
        case .needsPassword(let k): "The Mac is back and asks for its \(k)."
        case .closed: "Disconnected."
        }
    }
}
