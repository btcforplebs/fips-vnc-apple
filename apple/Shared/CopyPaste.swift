import Foundation
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#else
import AppKit
#endif

/// Copy and paste between this device and the Mac: plain text only, off until
/// the user turns it on. What the Mac copies lands on this device's clipboard;
/// this device's clipboard goes to the Mac only when the user taps Send, so a
/// password copied for something else never leaves by itself.
enum CopyPaste {
    static let settingKey = "copyPaste.v1"
    static let limit = 1024 * 1024

    /// Off unless switched on (a missing key reads false).
    static var isOn: Bool { UserDefaults.standard.bool(forKey: settingKey) }

    enum Outgoing: Equatable { case text(String), refused(String) }

    /// RFB's clipboard is Latin-1 with bare newlines.
    static func outgoing(_ s: String?) -> Outgoing {
        guard let s, !s.isEmpty else { return .refused("There's no text on this device's clipboard.") }
        let t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .precomposedStringWithCanonicalMapping   // é as one character, the only way Latin-1 has it
        guard let d = t.data(using: .isoLatin1) else {
            return .refused("Not sent: Screen Sharing's clipboard can't carry some of those characters (emoji, curly quotes, non-Latin letters).")
        }
        guard d.count <= limit else { return .refused("Not sent: that's more than 1 MB of text.") }
        return .text(t)
    }

    /// Text from the Mac, or nil to leave this device's clipboard alone.
    static func incoming(_ s: String, on: Bool) -> String? {
        guard on, !s.isEmpty, s.utf8.count <= limit * 2 else { return nil }
        return s
    }
}

@MainActor
protocol TextClipboard: AnyObject {
    var text: String? { get set }
    /// Asks without reading. True with a nil `text`: the system said no.
    var hasText: Bool { get }
}

@MainActor
final class SystemClipboard: TextClipboard {
    var hasText: Bool {
        #if os(iOS)
        UIPasteboard.general.hasStrings
        #else
        NSPasteboard.general.availableType(from: [.string]) != nil
        #endif
    }
    var text: String? {
        get {
            #if os(iOS)
            UIPasteboard.general.hasStrings ? UIPasteboard.general.string : nil
            #else
            NSPasteboard.general.string(forType: .string)
            #endif
        }
        set {
            guard let newValue else { return }
            #if os(iOS)
            // This device only: the Mac's text isn't passed on by Universal Clipboard.
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: newValue]], options: [.localOnly: true])
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(newValue, forType: .string)
            #endif
        }
    }
}
