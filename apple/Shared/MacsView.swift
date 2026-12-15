import SwiftUI

/// Home: the user's Macs, the route switch, and this device's npub.
struct MacsView: View {
    @EnvironmentObject var macs: SavedMacs
    @EnvironmentObject var session: Session
    /// iPhone and iPad go through FIPS Node's stream hop by default (the node on
    /// this device opens the link to the Mac; no route through the kernel).
    #if os(iOS)
    @AppStorage("useFipsNode") private var useFipsNode = true
    #else
    @AppStorage("useFipsNode") private var useFipsNode = false
    #endif
    @State private var fipsNodeOn: Bool?
    @State private var editing: SavedMac?
    @State private var connecting: SavedMac?
    @State private var copied = false
    private let npub = Mesh.npub
    #if os(iOS)
    static let viaFipsNodeNote = "Through FIPS Node on this device: its node opens the link to the Mac. The Mac must trust this device's FIPS Node npub."
    #else
    static let viaFipsNodeNote = "Through FIPS Node's VPN on this device, to the Mac's fd address. The Mac must trust this device's FIPS Node npub."
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("FIPS VNC").font(.largeTitle.weight(.bold)).foregroundStyle(Theme.textPrimary)
                    Quiet("See and control your Macs, straight over the FIPS mesh by their npub. Never the open internet.")
                }
                .padding(.horizontal, 4).padding(.top, 8)

                Panel("Your Macs") {
                    if macs.macs.isEmpty {
                        Quiet("No Macs yet. Add one by its FIPS npub (FIPS Node on that Mac shows it on Home).")
                    }
                    ForEach(macs.macs) { mac in
                        MacRow(mac: mac, connect: { connecting = mac }, edit: { editing = mac })
                    }
                    Button { editing = SavedMac(name: "", npub: "") } label: {
                        Label("Add a Mac", systemImage: "plus.circle.fill").foregroundStyle(Theme.cyan)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .macPlainButton()
                }

                Panel("Route") {
                    Toggle(isOn: $useFipsNode) {
                        Text("Use FIPS Node").foregroundStyle(Theme.textPrimary)
                    }
                    .tint(Theme.cyan)
                    Quiet(useFipsNode
                          ? Self.viaFipsNodeNote
                          : "Through this app's own FIPS node. No VPN needed. The Mac must let this app's npub in (below).")
                    HStack(spacing: 6) {
                        Circle().fill(fipsNodeOn == true ? Theme.green : Theme.textSecondary).frame(width: 8, height: 8)
                        Text(fipsNodeOn == nil ? "Checking FIPS Node…" : fipsNodeOn! ? "FIPS Node is on here" : "FIPS Node isn't running here")
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                }

                Panel("This device") {
                    if npub.isEmpty {
                        Quiet("Can't read this device's FIPS key from the Keychain. Unlock the device, then reopen the app.")
                    }
                    Text(shortNpub(npub)).font(.callout.monospaced()).foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                    HStack(spacing: 10) {
                        Button(copied ? "Copied" : "Copy npub") { copy(npub) }
                            .foregroundStyle(Theme.cyan).macPlainButton()
                        if let link = trustLink {
                            ShareLink(item: link) { Text("Send \"let me in\" link").foregroundStyle(Theme.cyan) }
                                .macPlainButton()
                        }
                    }
                    Quiet("Open the link on the Mac and tap Allow in FIPS Node there. Nothing is added without that tap.")
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 24)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .background(Theme.page.ignoresSafeArea())
        .task { fipsNodeOn = await Task.detached { FipsNodeRoute.isRunning() }.value }
        .sheet(item: $editing) { mac in EditMacSheet(mac: mac).environmentObject(macs) }
        .sheet(item: $connecting) { mac in
            ConnectSheet(mac: mac, route: useFipsNode ? .viaFipsNode : .ownNode)
                .environmentObject(macs).environmentObject(session)
        }
    }

    private var trustLink: URL? {
        var c = URLComponents()
        c.scheme = "fipsnode"
        c.host = "trust"
        c.queryItems = [.init(name: "npub", value: npub), .init(name: "name", value: "FIPS VNC"), .init(name: "from", value: "FIPS VNC")]
        return c.url
    }

    private func copy(_ s: String) {
        #if os(iOS)
        UIPasteboard.general.string = s
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #endif
        copied = true
    }
}

struct MacRow: View {
    let mac: SavedMac
    let connect: () -> Void
    let edit: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Button(action: connect) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(Theme.cyan).frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mac.name.isEmpty ? "Mac" : mac.name).foregroundStyle(Theme.textPrimary)
                        Text(shortNpub(mac.npub)).font(.caption.monospaced()).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 8)
                }
                .frame(minHeight: 52).contentShape(Rectangle())
            }
            .macPlainButton()
            .accessibilityLabel("Connect to \(mac.name)")
            Button(action: edit) {
                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Theme.textSecondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .macPlainButton()
            .accessibilityLabel("Edit \(mac.name)")
        }
        .padding(.horizontal, 10)
        .background(Theme.page.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct EditMacSheet: View {
    @EnvironmentObject var macs: SavedMacs
    @Environment(\.dismiss) private var dismiss
    @State var mac: SavedMac
    private var isNew: Bool { !macs.macs.contains { $0.id == mac.id } }
    private var problem: String? { SavedMacs.problem(npub: mac.npub) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Add a Mac" : "Edit Mac").font(.title2.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Panel {
                FieldRow(label: "Name") { TextField("Studio Mac", text: $mac.name) }
                FieldRow(label: "FIPS npub") {
                    TextField("npub1… or npub1….fips", text: $mac.npub)
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                }
                if !mac.npub.isEmpty, let problem { Text(problem).font(.footnote).foregroundStyle(Theme.amber) }
                FieldRow(label: "Mac user name (optional)") {
                    TextField("Short name you log in with", text: $mac.user)
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                }
            }
            PrimaryButton(title: isNew ? "Add" : "Save", disabled: problem != nil) {
                mac.npub = Mesh.clean(mac.npub)
                if mac.name.trimmingCharacters(in: .whitespaces).isEmpty { mac.name = "Mac" }
                macs.save(mac)
                dismiss()
            }
            HStack {
                Button("Cancel") { dismiss() }.foregroundStyle(Theme.textSecondary).macPlainButton()
                Spacer()
                if !isNew {
                    Button("Remove") { macs.remove(mac); dismiss() }.foregroundStyle(Theme.red).macPlainButton()
                }
            }
        }
        .padding(20)
        .frame(minWidth: 360)
        .background(Theme.page.ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }
}

struct ConnectSheet: View {
    @EnvironmentObject var macs: SavedMacs
    @EnvironmentObject var session: Session
    @Environment(\.dismiss) private var dismiss
    let mac: SavedMac
    let route: Session.Route
    @State private var user = ""
    @State private var password = ""
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(Theme.cyan)
                VStack(alignment: .leading) {
                    Text(mac.name).font(.title2.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    Text(route != .ownNode ? "Through FIPS Node" : "Through this app's FIPS node")
                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                }
            }
            Panel("Log in to the Mac") {
                FieldRow(label: "User name") {
                    TextField("Mac user name", text: $user)
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                }
                FieldRow(label: "Password") { SecureField("Mac password", text: $password) }
                Toggle(isOn: $remember) { Text("Remember on this device").foregroundStyle(Theme.textPrimary) }.tint(Theme.cyan)
                Quiet("Kept in this device's Keychain only. Screen Sharing must be on, on that Mac.")
            }
            if session.phase != .idle {
                HStack(spacing: 8) {
                    if session.isBusy { ProgressView().controlSize(.small) }
                    Text(session.phase.line).font(.footnote).foregroundStyle(isError ? Theme.amber : Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
            PrimaryButton(title: session.isBusy ? "Connecting…" : "Connect", disabled: session.isBusy) { go() }
            Button("Cancel") { session.disconnect(); dismiss() }.foregroundStyle(Theme.textSecondary).macPlainButton()
        }
        .padding(20)
        .frame(minWidth: 380)
        .background(Theme.page.ignoresSafeArea())
        .presentationDetents([.large])
        .onAppear {
            user = mac.user
            if mac.remembers, let p = KeyStore.read(mac.npub, service: KeyStore.passwordService) {
                password = p
                remember = true
            }
        }
        .onChange(of: session.framebuffer != nil) { _, connected in if connected { dismiss() } }
    }

    private var isError: Bool {
        if case .failed = session.phase { return true }
        if case .asking = session.phase { return password.isEmpty }
        return false
    }

    private func go() {
        var m = mac
        m.user = user
        if remember, !password.isEmpty {
            m.remembers = KeyStore.write(password, account: mac.npub, service: KeyStore.passwordService)
        } else if !remember {
            KeyStore.delete(mac.npub, service: KeyStore.passwordService)
            m.remembers = false
        }
        macs.save(m)
        session.connect(name: mac.name, npub: mac.npub, user: user, password: password, route: route)
    }
}
