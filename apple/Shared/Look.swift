import SwiftUI

// The FIPS apps' look (fips-apple app-common/Look.swift, on the
// FipsNodeTheme palette from fips-node-settings): navy page, rounded panels,
// cyan accents, quiet grey hints. Copied, not linked, so this app builds
// without the FIPS Node packages.
enum Theme {
    static let page = Color(hex: 0x0D1117)
    static let panel = Color(hex: 0x151525)
    static let border = Color(hex: 0x404060)
    static let textPrimary = Color(hex: 0xE0E0E0)
    static let textSecondary = Color(hex: 0x909090)
    static let cyan = Color(hex: 0x5AB7E0)
    static let green = Color(hex: 0x40A060)
    static let red = Color(hex: 0xF87171)
    static let amber = Color(hex: 0xF59E0B)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension View {
    @ViewBuilder func macPlainButton() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }
}

struct Panel<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct Quiet: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.footnote).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A filled cyan button, full width.
struct PrimaryButton: View {
    let title: String
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.body.weight(.semibold))
                .foregroundStyle(disabled ? Theme.textSecondary : Theme.page)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(disabled ? Theme.border : Theme.cyan, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .macPlainButton()
        .disabled(disabled)
    }
}

/// A labelled input on a panel.
struct FieldRow<Field: View>: View {
    let label: String
    @ViewBuilder var field: Field
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.footnote).foregroundStyle(Theme.textSecondary)
            field
                .textFieldStyle(.plain)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(Theme.page, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .foregroundStyle(Theme.textPrimary)
        }
    }
}

/// `npub1abcdefgh…uvwxyz`: enough to compare with what the other device shows.
func shortNpub(_ n: String) -> String {
    n.count > 22 ? "\(n.prefix(13))…\(n.suffix(6))" : n
}
