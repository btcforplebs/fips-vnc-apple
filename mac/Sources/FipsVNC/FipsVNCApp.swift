import AppKit
import SwiftUI

@main
struct FipsVNCMain {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--probe"), i + 1 < args.count {
            Probe.run(npub: args[i + 1])
        } else {
            FipsVNCApp.main()
        }
    }
}

/// Headless check: dial the npub over the mesh with RoyalVNCKit and print
/// each phase. With FIPSVNC_USER/FIPSVNC_PASS set it logs in.
enum Probe {
    static func run(npub: String) {
        print("this device \(Mesh.npub)")
        MainActor.assumeIsolated {
            let s = Session()
            s.username = ProcessInfo.processInfo.environment["FIPSVNC_USER"] ?? ""
            s.password = ProcessInfo.processInfo.environment["FIPSVNC_PASS"] ?? ""
            s.onPhase = { p in
                print("phase \(p)")
                switch p {
                case .failed, .closed: exit(0)
                case .connected: DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
                default: break
                }
            }
            s.connect(npub: npub)
            objc_setAssociatedObject(NSApplication.shared, "s", s, .OBJC_ASSOCIATION_RETAIN)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { print("timeout"); exit(1) }
        RunLoop.main.run()
    }
}

struct FipsVNCApp: App {
    @StateObject private var session = Session()
    var body: some Scene {
        WindowGroup("FIPS VNC") {
            ContentView().environmentObject(session)
        }
    }
}

struct FramebufferHost: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ContentView: View {
    @EnvironmentObject var session: Session
    @AppStorage("lastMac") private var mac = ""
    @AppStorage("lastUser") private var user = ""
    @State private var password = ""

    var body: some View {
        if let fb = session.framebufferView {
            FramebufferHost(view: fb)
                .frame(minWidth: 640, minHeight: 400)
                .toolbar { Button("Disconnect") { session.disconnect() } }
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share a Mac's screen over FIPS").font(.title2.weight(.semibold))
            Text("Straight over the mesh by the Mac's FIPS address. Never the open internet.")
                .foregroundStyle(.secondary)
            TextField("Mac's npub or npub….fips", text: $mac).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Mac user name", text: $user).textFieldStyle(.roundedBorder)
                SecureField("Mac password", text: $password).textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("Connect") {
                    session.username = user
                    session.password = password
                    session.connect(npub: mac)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(mac.isEmpty || busy)
                Text(statusLine).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("This device").foregroundStyle(.secondary)
                Text(Mesh.npub).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Mesh.npub, forType: .string)
                }
            }
            Text("The far Mac must let this device in before it can connect.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 560)
    }

    private var busy: Bool {
        switch session.phase {
        case .starting, .dialing, .asking: true
        default: false
        }
    }

    private var statusLine: String {
        switch session.phase {
        case .idle: ""
        case .starting: "Starting this device's node…"
        case .dialing: "Dialing over FIPS…"
        case .asking(let k): "The Mac asks for its \(k)"
        case .connected(let s): "Connected \(s)"
        case .failed(let m): m
        case .closed: "Closed"
        }
    }
}
