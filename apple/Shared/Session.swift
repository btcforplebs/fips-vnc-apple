import Foundation
import RoyalVNCKit

/// Where framebuffer changes go: the platform's screen view.
@MainActor
protocol FrameSink: AnyObject {
    func framebufferDidResize(_ fb: VNCFramebuffer)
    func framebufferDidUpdate(_ fb: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16)
    func cursorDidUpdate(_ cursor: VNCCursor)
}

/// One screen-sharing session: a route to the Mac's port 5900 (this app's
/// own node, or FIPS Node's tunnel) and a RoyalVNCKit connection over it.
@MainActor
final class Session: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, starting, dialing(String), asking(String), connected(String), failed(String), closed
    }
    enum Route: String {
        case ownNode
        /// FIPS Node's tunnel, dialed through the kernel (the Mac): RouteGuard.
        case fipsNode
        /// FIPS Node's bridge `stream` (iPhone, iPad): never the kernel's routing.
        case fipsNodeStream

        /// "Use FIPS Node" on this platform.
        static var viaFipsNode: Route {
            #if os(iOS)
            .fipsNodeStream
            #else
            .fipsNode
            #endif
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var framebuffer: VNCFramebuffer?
    @Published private(set) var macName = ""
    weak var sink: FrameSink?
    var onPhase: ((Phase) -> Void)?

    private var username = ""
    private var password = ""
    private(set) var connection: VNCConnection?
    /// The own-node route's loopback forward, closed when the session ends.
    private var forwardPort: UInt16?
    /// The FIPS Node stream route's loopback port, closed the same way (Tron M1).
    private var streamForward: StreamHop.Forward?
    /// FIPS Node route only: re-run before the login leaves (audit S3).
    private var routeCheck: (() throws -> Void)?
    /// The route this session dialed; FIPS Node's needs `routeCheck` (Tron L1).
    private var route: Route?
    /// The dial in flight; Cancel retires it before it can log in.
    private var dial = DialGate()

    var isBusy: Bool {
        switch phase {
        case .starting, .dialing, .asking: true
        default: false
        }
    }

    private func set(_ p: Phase) {
        phase = p
        onPhase?(p)
    }

    func connect(name: String, npub: String, user: String, password: String, route: Route) {
        guard !isBusy, connection == nil else { return }
        macName = name
        username = user
        self.password = password
        set(.starting)
        self.route = route
        routeCheck = nil
        let ticket = dial.begin()
        Task.detached { [weak self] in
            do {
                let host: String
                let port: UInt16
                switch route {
                case .ownNode:
                    try Mesh.start()
                    try Mesh.waitForPeer()
                    await self?.dialing("over this device's FIPS node", ticket)
                    host = "127.0.0.1"
                    port = try Mesh.forward(npub: npub)
                    await self?.setForward(port, ticket)
                case .fipsNode:
                    guard let own = FipsNodeRoute.ownAddress() else {
                        throw Mesh.Failure(message: "FIPS Node isn't on. Turn it on, or switch off \"Use FIPS Node\".")
                    }
                    await self?.dialing("through FIPS Node", ticket)
                    host = try FipsNodeRoute.prepare(npub: npub)
                    port = 5900
                    let check = { try RouteGuard.check(to: host, own: own) }
                    try check()
                    await self?.setRouteCheck(check, ticket)
                case .fipsNodeStream:
                    await self?.dialing("through FIPS Node", ticket)
                    let offer = try StreamHop.ask(npub: npub, port: 5900)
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

    // A cancelled dial's late results are dropped, and anything it opened is closed.
    private func dialing(_ how: String, _ t: UInt64) { if dial.admits(t) { set(.dialing(how)) } }
    private func setForward(_ p: UInt16, _ t: UInt64) {
        if dial.admits(t) { forwardPort = p } else { Mesh.unforward(p) }
    }
    private func setStreamForward(_ f: StreamHop.Forward, _ t: UInt64) {
        if dial.admits(t) { streamForward = f } else { f.cancel() }
    }
    private func setRouteCheck(_ c: @escaping () throws -> Void, _ t: UInt64) { if dial.admits(t) { routeCheck = c } }
    private func dialFailed(_ error: Error, _ t: UInt64) {
        guard dial.admits(t) else { return }
        closeForward()
        set(.failed(error.localizedDescription))
    }

    /// Audit S3 at the moments anything typed could leave: a FIPS Node session
    /// with no check on record is refused, never waved through (Tron L1).
    private func checkRoute() throws {
        guard route == .fipsNode else { return }
        guard let c = routeCheck else { throw RouteGuard.Refusal.noRoute }
        try c()
    }

    /// Stop a session whose route failed the check, keeping the reason on screen.
    private func refuse(_ error: Error, _ connection: VNCConnection) {
        password = ""
        framebuffer = nil
        set(.failed(error.localizedDescription))
        connection.disconnect()
    }

    private func closeForward() {
        if let p = forwardPort { Mesh.unforward(p) }
        forwardPort = nil
        streamForward?.cancel()
        streamForward = nil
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
                                              isClipboardRedirectionEnabled: false,
                                              colorDepth: .depth24Bit,
                                              frameEncodings: .default)
        let c = VNCConnection(settings: settings)
        c.delegate = self
        connection = c
        c.connect()
    }

    func disconnect() {
        let dialing = connection == nil && isBusy
        dial.cancel()
        if dialing {
            password = ""
            set(.idle)
        }
        connection?.disconnect()
        closeForward()
        routeCheck = nil
    }
}

extension Session: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let why = connectionState.error.map { $0.localizedDescription }
        Task { @MainActor in
            // A late event from an earlier connection must not clear this one's state (Tron L1).
            guard status == .disconnected, connection === self.connection else { return }
            self.framebuffer = nil
            self.connection = nil
            self.closeForward()
            self.routeCheck = nil
            if case .failed = self.phase { return }   // keep a route-check refusal on screen
            self.set(why.map { .failed($0) } ?? .closed)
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
            // Audit S3: the route may have changed since the dial; check again
            // at the moment the login would leave this device.
            do { try self.checkRoute() } catch {
                completion(nil)
                self.refuse(error, connection)
                return
            }
            self.set(.asking(kind))
            if self.password.isEmpty {
                completion(nil)
            } else if authenticationType.requiresUsername {
                completion(VNCUsernamePasswordCredential(username: self.username, password: self.password))
            } else {
                completion(VNCPasswordCredential(password: self.password))
            }
            self.password = ""
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in
            // A no-login server never asks for credentials; check before keys
            // and clicks can flow (Tron L2).
            do { try self.checkRoute() } catch {
                self.refuse(error, connection)
                return
            }
            self.framebuffer = framebuffer
            self.set(.connected("\(Int(framebuffer.size.width))×\(Int(framebuffer.size.height))"))
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in
            self.framebuffer = framebuffer
            self.sink?.framebufferDidResize(framebuffer)
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer,
                                x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        Task { @MainActor in self.sink?.framebufferDidUpdate(framebuffer, x: x, y: y, width: width, height: height) }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        Task { @MainActor in self.sink?.cursorDidUpdate(cursor) }
    }
}

extension Session.Phase {
    /// One line for the user.
    var line: String {
        switch self {
        case .idle: ""
        case .starting: "Starting this device's FIPS node…"
        case .dialing(let how): "Dialing the Mac \(how)…"
        case .asking(let k): "The Mac asked for its \(k)."
        case .connected(let s): "Connected, \(s)"
        case .failed(let m): m
        case .closed: "Disconnected."
        }
    }
}
