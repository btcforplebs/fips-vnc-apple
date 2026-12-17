import SwiftUI

/// Home: the user's Macs and FIPS Node on this device (the only route: the
/// app has no node of its own).
struct MacsView: View {
    @EnvironmentObject var macs: SavedMacs
    @EnvironmentObject var session: Session
    @Environment(\.scenePhase) private var scenePhase
    @State private var fipsNodeOn: Bool?
    @State private var editing: SavedMac?
    @State private var connecting: SavedMac?
    #if os(iOS)
    static let routeNote = "FIPS Node on this device opens the link to the Mac. The Mac must trust this device's FIPS Node npub (FIPS Node shows it on Home)."
    #else
    static let routeNote = "Through FIPS Node's VPN on this device, to the Mac's fd address. The Mac must trust this device's FIPS Node npub (FIPS Node shows it on Home)."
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

                Panel("FIPS Node") {
                    HStack(spacing: 6) {
                        Circle().fill(fipsNodeOn == true ? Theme.green : fipsNodeOn == false ? Theme.amber : Theme.textSecondary)
                            .frame(width: 8, height: 8)
                        Text(fipsNodeOn == nil ? "Checking FIPS Node…" : fipsNodeOn! ? "FIPS Node is on here" : "Install/turn on FIPS Node")
                            .font(.footnote.weight(fipsNodeOn == false ? .semibold : .regular))
                            .foregroundStyle(fipsNodeOn == false ? Theme.amber : Theme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    Quiet(fipsNodeOn == false ? StreamHop.notOn : Self.routeNote)
                    if fipsNodeOn == false {
                        Button("Check again") { Task { await checkFipsNode() } }
                            .foregroundStyle(Theme.cyan).macPlainButton()
                    }
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 24)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .background(Theme.page.ignoresSafeArea())
        .task { await checkFipsNode() }
        .onChange(of: scenePhase) { _, p in if p == .active { Task { await checkFipsNode() } } }
        .sheet(item: $editing) { mac in EditMacSheet(mac: mac).environmentObject(macs) }
        .sheet(item: $connecting) { mac in
            ConnectSheet(mac: mac).environmentObject(macs).environmentObject(session)
        }
    }

    /// A hint only: any local app can answer on the bridge port, so the
    /// route itself is still checked at connect time (RouteGuard / StreamHop).
    private func checkFipsNode() async {
        fipsNodeOn = nil
        fipsNodeOn = await Task.detached { FipsNodeRoute.isRunning() }.value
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
                mac.npub = MeshName.clean(mac.npub)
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
    @State private var user = ""
    @State private var password = ""
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(Theme.cyan)
                VStack(alignment: .leading) {
                    Text(mac.name).font(.title2.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    Text("Through FIPS Node")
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
        session.connect(name: mac.name, npub: mac.npub, user: user, password: password)
    }
}
