import SwiftUI

/// The setup steps. `failed` marks one only when the app knows it's that one.
struct SetupSteps: View {
    var failed: SetupStep?
    /// This device's FIPS Node npub, when FIPS Node is on.
    var npub: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(SetupStep.allCases) { step in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: failed == step ? "exclamationmark.circle.fill" : "\(step.rawValue + 1).circle")
                        .foregroundStyle(failed == step ? Theme.amber : Theme.cyan)
                        .accessibilityLabel(failed == step ? "This step failed" : "Step \(step.rawValue + 1)")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(step.title).font(.subheadline.weight(.medium)).foregroundStyle(failed == step ? Theme.amber : Theme.textPrimary)
                        Quiet(step.how)
                        if step == .macTrust { npubRow }
                    }
                }
            }
        }
    }

    @ViewBuilder private var npubRow: some View {
        if let npub {
            Text(npub).font(.caption.monospaced()).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            Button(copied ? "Copied" : "Copy npub") {
                SystemClipboard().text = npub
                copied = true
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(Theme.cyan).macPlainButton().frame(minHeight: 32)
        } else {
            Quiet("Turn on FIPS Node here to see it.")
        }
    }
}

/// Once per FIPS Node: the user compares its npub, so an app posing as FIPS
/// Node never gets a login.
struct NodeCheck: View {
    @EnvironmentObject var session: Session
    let npub: String

    /// As FIPS Node's Home shortens it.
    static func short(_ n: String) -> String { "\(n.prefix(10))…\(n.suffix(6))" }

    var body: some View {
        Panel("Compare FIPS Node's npub") {
            Quiet("Open FIPS Node. Its Home must show this npub under Address. Compare it once; FIPS VNC remembers it. Nothing has been sent yet.")
            Text(Self.short(npub)).font(.body.monospaced().weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Text(npub).font(.caption.monospaced()).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            PrimaryButton(title: "It's the same") { session.confirmNode(matches: true) }
            Button { session.confirmNode(matches: false) } label: {
                Text("It's different").foregroundStyle(Theme.amber).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
            .macPlainButton()
        }
    }
}

/// Over the last picture while a dropped session comes back, or can't.
struct ReconnectCard: View {
    @EnvironmentObject var session: Session
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch session.phase {
            case .needsPassword:
                Text(session.phase.line).foregroundStyle(Theme.textPrimary)
                FieldRow(label: "Password") { SecureField("Mac password", text: $password).onSubmit(send) }
                PrimaryButton(title: "Log in", disabled: password.isEmpty, action: send)
                closeButton("Cancel")
            case .lost(let t):
                Text(t.message).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                if let s = t.step { Quiet("\(s.title). \(s.how)") }
                PrimaryButton(title: "Reconnect") { session.reconnect() }
                closeButton("Close")
            default:
                HStack(spacing: 10) {
                    ProgressView()
                    Text(session.phase.line).foregroundStyle(Theme.textPrimary)
                }
                .accessibilityElement(children: .combine)
                closeButton("Cancel")
            }
        }
        .padding(20)
        .frame(maxWidth: 360)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(20)
        .onDisappear { password = "" }
    }

    private func closeButton(_ title: String) -> some View {
        Button { session.disconnect() } label: {
            Text(title).foregroundStyle(Theme.textSecondary).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .macPlainButton()
    }

    private func send() {
        let p = password
        password = ""
        session.submit(password: p)
    }
}

/// The licences RoyalVNCKit, CryptoSwift and libsecp256k1 ask an app to carry.
struct LicencesSheet: View {
    @Environment(\.dismiss) private var dismiss
    private static let text = Bundle.main.url(forResource: "Licences", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView { Text(Self.text).font(.caption).foregroundStyle(Theme.textSecondary).frame(maxWidth: .infinity, alignment: .leading) }
            PrimaryButton(title: "Done") { dismiss() }
        }
        .padding(20)
        .frame(minWidth: 360, minHeight: 360)
        .background(Theme.page.ignoresSafeArea())
    }
}
