import AppKit
import SwiftUI
import RoyalVNCKit

@main
struct FipsVNCMacMain {
    static func main() {
        #if DEBUG
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--probe"), i + 1 < args.count {
            Probe.run(npub: args[i + 1])
            return
        }
        #endif
        FipsVNCMacApp.main()
    }
}

#if DEBUG

/// Headless check: dial the npub through FIPS Node's tunnel with RoyalVNCKit
/// and print each phase. FIPSVNC_USER/FIPSVNC_PASS log in.
enum Probe {
    static func run(npub: String) {
        let env = ProcessInfo.processInfo.environment
        MainActor.assumeIsolated {
            let s = Session()
            s.onPhase = { p in
                print("phase \(p)")
                switch p {
                case .failed, .lost, .closed, .confirmNode: exit(0)
                case .connected: DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
                default: break
                }
            }
            s.connect(name: "probe", npub: npub, user: env["FIPSVNC_USER"] ?? "", password: env["FIPSVNC_PASS"] ?? "",
                      route: .fipsNode)
            objc_setAssociatedObject(NSApplication.shared, "s", s, .OBJC_ASSOCIATION_RETAIN)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { print("timeout"); exit(1) }
        RunLoop.main.run()
    }
}

#endif

struct FipsVNCMacApp: App {
    @StateObject private var macs = SavedMacs()
    @StateObject private var session = Session()
    @AppStorage(CopyPaste.settingKey) private var copyPaste = false
    var body: some Scene {
        WindowGroup("FIPS VNC") {
            Group {
                if session.isConnected, let fb = session.framebuffer, let c = session.connection {
                    MacScreen(framebuffer: fb, connection: c, session: session)
                        .id(ObjectIdentifier(c))   // a reconnect brings a new one
                        .frame(minWidth: 640, minHeight: 400)
                        .toolbar {
                            ToolbarItem { Text(session.notice ?? session.macName).foregroundStyle(.secondary) }
                            if copyPaste {
                                ToolbarItem { Button("Send copied text") { session.sendClipboard() } }
                            }
                            ToolbarItem { Button("Disconnect") { session.disconnect() } }
                        }
                } else if session.framebuffer != nil {
                    ReconnectCard().frame(minWidth: 640, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
                        .background(Theme.page)
                } else {
                    MacsView().frame(minWidth: 480, minHeight: 560)
                }
            }
            .environmentObject(macs)
            .environmentObject(session)
            .preferredColorScheme(.dark)
            .task { DemoSeed.applyIfAsked(macs: macs, session: session) }
        }
    }
}

/// RoyalVNCKit's own Mac view (mouse, keys, scaling), fed by the session.
struct MacScreen: NSViewRepresentable {
    let framebuffer: VNCFramebuffer
    let connection: VNCConnection
    let session: Session

    func makeNSView(context: Context) -> VNCCAFramebufferView {
        let v = VNCCAFramebufferView(frame: CGRect(origin: .zero, size: framebuffer.cgSize), framebuffer: framebuffer,
                                     connection: connection, connectionDelegate: session)
        let sink = Sink(view: v, connection: connection)
        context.coordinator.sink = sink
        session.sink = sink
        return v
    }

    func updateNSView(_ v: VNCCAFramebufferView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var sink: Sink? }

    @MainActor
    final class Sink: FrameSink {
        weak var view: VNCCAFramebufferView?
        let connection: VNCConnection
        init(view: VNCCAFramebufferView, connection: VNCConnection) {
            self.view = view
            self.connection = connection
        }
        func framebufferDidResize(_ fb: VNCFramebuffer) { view?.connection(connection, didResizeFramebuffer: fb) }
        func framebufferDidUpdate(_ fb: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
            view?.connection(connection, didUpdateFramebuffer: fb, x: x, y: y, width: width, height: height)
        }
        func cursorDidUpdate(_ cursor: VNCCursor) { view?.connection(connection, didUpdateCursor: cursor) }
    }
}
