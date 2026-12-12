import AppKit
import Foundation
import RoyalVNCKit

/// One screen-sharing session: the mesh forwarder plus a RoyalVNCKit
/// connection to it. The far Mac sees an ordinary VNC client.
@MainActor
final class Session: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, starting, dialing, asking(String), connected(String), failed(String), closed
    }
    @Published var phase: Phase = .idle
    @Published var framebufferView: VNCCAFramebufferView?

    var username = ""
    var password = ""
    /// Called with each phase change (probe mode prints them).
    var onPhase: ((Phase) -> Void)?

    private(set) var connection: VNCConnection?

    private func set(_ p: Phase) {
        phase = p
        onPhase?(p)
    }

    func connect(npub: String) {
        set(.starting)
        Task.detached { [weak self] in
            do {
                try Mesh.start()
                try Mesh.waitForPeer()
                await self?.set(.dialing)
                let port = try Mesh.forward(npub: npub)
                await self?.open(port: port)
            } catch {
                await self?.set(.failed(error.localizedDescription))
            }
        }
    }

    private func open(port: UInt16) {
        let settings = VNCConnection.Settings(isDebugLoggingEnabled: false,
                                              hostname: "127.0.0.1",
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
        connection?.disconnect()
    }
}

extension Session: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let why = connectionState.error.map { "\($0.localizedDescription)" }
        Task { @MainActor in
            switch status {
            case .disconnected:
                self.framebufferView = nil
                self.set(why.map { .failed($0) } ?? .closed)
            default: break
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection, credentialFor authenticationType: VNCAuthenticationType,
                                completion: @escaping ((any VNCCredential)?) -> Void) {
        let kind: String
        switch authenticationType {
        case .appleRemoteDesktop: kind = "Mac login (Apple Remote Desktop)"
        case .vnc: kind = "VNC password"
        case .ultraVNCMSLogonII: kind = "UltraVNC login"
        @unknown default: kind = "login"
        }
        Task { @MainActor in
            self.set(.asking(kind))
            if self.password.isEmpty {
                completion(nil)
            } else if authenticationType.requiresUsername {
                completion(VNCUsernamePasswordCredential(username: self.username, password: self.password))
            } else {
                completion(VNCPasswordCredential(password: self.password))
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in
            let v = VNCCAFramebufferView(frame: CGRect(origin: .zero, size: framebuffer.size.cgSize),
                                         framebuffer: framebuffer, connection: connection, connectionDelegate: self)
            self.framebufferView = v
            self.set(.connected("\(Int(framebuffer.size.width))×\(Int(framebuffer.size.height))"))
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        Task { @MainActor in self.framebufferView?.connection(connection, didResizeFramebuffer: framebuffer) }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer,
                                x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        Task { @MainActor in
            self.framebufferView?.connection(connection, didUpdateFramebuffer: framebuffer, x: x, y: y, width: width, height: height)
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        Task { @MainActor in self.framebufferView?.connection(connection, didUpdateCursor: cursor) }
    }
}
