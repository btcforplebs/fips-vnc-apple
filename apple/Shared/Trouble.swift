import Foundation
import Network
import RoyalVNCKit

/// The setup steps, in order, as the app lists them.
enum SetupStep: Int, CaseIterable, Identifiable {
    case fipsNodeHere, macSharing, macTrust, login
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .fipsNodeHere: "FIPS Node is on, on this device"
        case .macSharing: "Screen Sharing is on, on the Mac"
        case .macTrust: "The Mac trusts this device"
        case .login: "Your Mac user name and password"
        }
    }

    var how: String {
        switch self {
        case .fipsNodeHere: "Install FIPS Node, open it and turn it on."
        case .macSharing: "On the Mac: System Settings › General › Sharing › Screen Sharing. The Mac must be awake, with FIPS Node on."
        case .macTrust: "In FIPS Node on the Mac, open Peers and add this device's FIPS Node npub:"
        case .login: "The ones you log in to that Mac with. The account must be allowed under Screen Sharing."
        }
    }
}

/// Why a session couldn't start or ended. `step` is set only when the app
/// really knows which setup step failed: a Mac that stays silent looks the
/// same whether it's off, not sharing, or doesn't trust this device.
struct Trouble: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
    var step: SetupStep?
    /// Dialing again by itself could help. Never for a refused login (a Mac
    /// locks an account after too many) or a route that failed its check.
    var retry = false
    /// The Mac refused the login: a saved password must not be sent again.
    var loginRefused = false

    static let silentMac = Trouble(message: "FIPS Node is on here, but the Mac didn't answer. FIPS VNC can't tell which one it is: the Mac is asleep or off the mesh, Screen Sharing is off, or the Mac doesn't trust this device yet.", retry: true)
    static let lost = Trouble(message: "The connection to the Mac was lost.", retry: true)
    /// It broke the protocol: never dialed again by itself.
    static let unreadable = Trouble(message: "The Mac sent something FIPS VNC can't read, so the session was ended.")
    static let tooSlow = Trouble(message: "The Mac took too long to answer.", retry: true)

    /// `loginSent`: this attempt already handed over a login.
    static func from(_ error: Error?, loginSent: Bool) -> Trouble {
        guard let error else { return lost }
        if let t = error as? Trouble { return t }
        if let r = error as? RouteGuard.Refusal {
            return Trouble(message: r.localizedDescription, retry: r == .noRoute)
        }
        if let v = error as? VNCError {
            switch v {
            case .authentication(let a): return login(a)
            case .connection(let c): return connection(c, loginSent: loginSent)
            case .protocol(.noData): return dropped(loginSent)
            case .protocol: return unreadable
            }
        }
        // RoyalVNCKit throws some of these without their VNCError wrapper.
        if let c = error as? VNCError.ConnectionError { return connection(c, loginSent: loginSent) }
        if let a = error as? VNCError.AuthenticationError { return login(a) }
        if let n = error as? NWError { return network(n, loginSent: loginSent) }
        return Trouble(message: error.localizedDescription)
    }

    private static func login(_ a: VNCError.AuthenticationError) -> Trouble {
        switch a {
        case .noAuthenticationDataProvided:
            Trouble(message: "The Mac asked for a login. Enter your Mac user name and password.", step: .login)
        // RoyalVNCKit gave up before it sent anything: not the Mac's doing.
        case .ardAuthenticationFailed, .ultraVNCMSLogonIIAuthenticationFailed:
            Trouble(message: "FIPS VNC couldn't prepare the login, so nothing was sent. Try again.")
        case .securityHandshakingFailed:
            Trouble(message: "The Mac refused that user name or password, or that account may not use Screen Sharing.", step: .login, loginRefused: true)
        default:
            Trouble(message: a.localizedDescription)
        }
    }

    private static func connection(_ c: VNCError.ConnectionError, loginSent: Bool) -> Trouble {
        switch c {
        case .closedDuringHandshake(_, let e as VNCError) where e.isUnreadable: unreadable
        case .closedDuringHandshake(let phase, _) where phase == "Receive Protocol Version": silentMac
        case .failed(let e as NWError): network(e, loginSent: loginSent)
        default: dropped(loginSent)
        }
    }

    private static func network(_ e: NWError, loginSent: Bool) -> Trouble {
        switch e {
        // Only the Mac app dials the Mac itself: a reset to its SYN is that
        // Mac saying nothing listens on 5900.
        case .posix(.ECONNREFUSED):
            Trouble(message: "The Mac answered, but Screen Sharing is off there.", step: .macSharing, retry: true)
        case .posix(.ETIMEDOUT), .posix(.EHOSTUNREACH), .posix(.ENETUNREACH): loginSent ? dropped(true) : silentMac
        default: dropped(loginSent)
        }
    }

    /// A Mac may simply hang up on a bad login, so a line that dies between the
    /// login and the picture is never dialed again by itself.
    private static func dropped(_ loginSent: Bool) -> Trouble {
        loginSent ? Trouble(message: "The Mac hung up after the login was sent. Check your user name and password, then try again.") : lost
    }
}

private extension VNCError {
    /// What arrived makes no sense (a line that just ended is `.noData`).
    var isUnreadable: Bool {
        switch self {
        case .protocol(.noData): false
        case .protocol: true
        default: false
        }
    }
}
