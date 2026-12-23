import SwiftUI
import UIKit
import CoreImage
import RoyalVNCKit

/// The far Mac's screen, full-bleed. Pinch to zoom, two fingers to pan,
/// tap to click, two-finger tap for a right click, drag with one finger to
/// drag. The keyboard button brings up the keyboard with a key bar.
struct RemoteScreen: View {
    @EnvironmentObject var session: Session
    @State private var keyboard = false
    @AppStorage(CopyPaste.settingKey) private var copyPaste = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            if let fb = session.framebuffer {
                ScreenHost(framebuffer: fb, session: session, keyboard: $keyboard).ignoresSafeArea()
                    .allowsHitTesting(session.isConnected)
            }
            if !session.isConnected {
                Color.black.opacity(0.6).ignoresSafeArea()
                ReconnectCard().frame(maxHeight: .infinity)
            }
            HStack(spacing: 8) {
                Text(session.macName).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(session.isConnected ? session.notice ?? session.phase.line : "Not connected").font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Spacer(minLength: 8)
                if copyPaste {
                    Button { session.sendClipboard() } label: {
                        Image(systemName: "doc.on.clipboard").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Send copied text to the Mac")
                }
                Button { keyboard.toggle() } label: {
                    Image(systemName: keyboard ? "keyboard.chevron.compact.down" : "keyboard")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(keyboard ? "Hide keyboard" : "Show keyboard")
                Button { session.disconnect() } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Disconnect")
            }
            .foregroundStyle(Theme.cyan)
            .padding(.leading, 14).padding(.trailing, 4)
            .background(Theme.panel.opacity(0.92), in: Capsule())
            .padding(.horizontal, 10).padding(.top, 4)
        }
        .onChange(of: session.isConnected) { _, on in if !on { keyboard = false } }
        .statusBarHidden()
    }
}

struct ScreenHost: UIViewRepresentable {
    let framebuffer: VNCFramebuffer
    let session: Session
    @Binding var keyboard: Bool

    func makeUIView(context: Context) -> ZoomView {
        let v = ZoomView(framebuffer: framebuffer, session: session)
        session.sink = v.screen
        return v
    }

    func updateUIView(_ v: ZoomView, context: Context) {
        v.screen.show(framebuffer)   // a reconnect brings a new one
        if keyboard, !v.screen.isFirstResponder { v.screen.becomeFirstResponder() }
        if !keyboard, v.screen.isFirstResponder { v.screen.resignFirstResponder() }
    }
}

/// A scroll view that zooms the screen view, fitting it on first layout.
final class ZoomView: UIScrollView, UIScrollViewDelegate {
    let screen: ScreenView
    private var fitted = false

    init(framebuffer: VNCFramebuffer, session: Session) {
        screen = ScreenView(framebuffer: framebuffer, session: session)
        super.init(frame: .zero)
        backgroundColor = .black
        delegate = self
        addSubview(screen)
        contentSize = screen.bounds.size
        maximumZoomScale = 4
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        // One finger is the Mac's pointer; two fingers move the view.
        panGestureRecognizer.minimumNumberOfTouches = 2
    }
    required init?(coder: NSCoder) { fatalError() }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { screen }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fit = min(bounds.width / max(screen.bounds.width, 1), bounds.height / max(screen.bounds.height, 1))
        minimumZoomScale = fit
        if !fitted, bounds.width > 0 {
            fitted = true
            zoomScale = fit
        }
        centre()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

    private func centre() {
        let dx = max(0, (bounds.width - contentSize.width) / 2)
        let dy = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }
}

/// Draws the framebuffer (1 point = 1 remote pixel; the scroll view scales)
/// and turns touches and keys into the Mac's mouse and keyboard.
final class ScreenView: UIView, FrameSink, UIKeyInput {
    private var framebuffer: VNCFramebuffer
    private weak var session: Session?
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var dirty = true
    private var link: CADisplayLink?
    private var sticky: [VNCKeyCode] = []
    private lazy var keyBar = KeyBar { [weak self] key in self?.tapKey(key) }

    init(framebuffer: VNCFramebuffer, session: Session) {
        self.framebuffer = framebuffer
        self.session = session
        super.init(frame: CGRect(origin: .zero, size: framebuffer.cgSize))
        layer.contentsGravity = .resize
        layer.magnificationFilter = .linear
        isMultipleTouchEnabled = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
        let right = UITapGestureRecognizer(target: self, action: #selector(rightClick(_:)))
        right.numberOfTouchesRequired = 2
        let drag = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
        drag.maximumNumberOfTouches = 1
        [tap, right, drag].forEach(addGestureRecognizer)
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }
    required init?(coder: NSCoder) { fatalError() }

    override func removeFromSuperview() {
        link?.invalidate()
        super.removeFromSuperview()
    }

    // MARK: Frames

    func show(_ fb: VNCFramebuffer) {
        if fb !== framebuffer { framebufferDidResize(fb) }
    }

    func framebufferDidResize(_ fb: VNCFramebuffer) {
        framebuffer = fb
        bounds = CGRect(origin: .zero, size: fb.cgSize)
        (superview as? UIScrollView)?.contentSize = fb.cgSize
        dirty = true
    }

    func framebufferDidUpdate(_ fb: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        dirty = true
    }

    func cursorDidUpdate(_ cursor: VNCCursor) {}

    @objc private func tick() {
        guard dirty, let image = framebuffer.ciImage,
              let cg = ci.createCGImage(image, from: image.extent) else { return }
        dirty = false
        layer.contents = cg
    }

    // MARK: Pointer

    private func point(_ g: UIGestureRecognizer) -> (UInt16, UInt16) {
        let p = g.location(in: self)
        let x = min(max(p.x, 0), bounds.width - 1), y = min(max(p.y, 0), bounds.height - 1)
        return (UInt16(x), UInt16(y))
    }

    @objc private func click(_ g: UITapGestureRecognizer) {
        let (x, y) = point(g)
        let c = session?.connection
        c?.mouseMove(x: x, y: y)
        c?.mouseButtonDown(.left, x: x, y: y)
        c?.mouseButtonUp(.left, x: x, y: y)
    }

    @objc private func rightClick(_ g: UITapGestureRecognizer) {
        let (x, y) = point(g)
        session?.connection?.mouseButtonDown(.right, x: x, y: y)
        session?.connection?.mouseButtonUp(.right, x: x, y: y)
    }

    @objc private func drag(_ g: UIPanGestureRecognizer) {
        let (x, y) = point(g)
        let c = session?.connection
        switch g.state {
        case .began: c?.mouseButtonDown(.left, x: x, y: y)
        case .changed: c?.mouseMove(x: x, y: y)
        default: c?.mouseButtonUp(.left, x: x, y: y)
        }
    }

    // MARK: Keys

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { keyBar }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }

    func insertText(_ text: String) {
        let keys = text == "\n" ? [VNCKeyCode.return] : VNCKeyCode.keyCodesFrom(characters: text)
        keys.forEach(press)
    }

    func deleteBackward() { press(.delete) }

    private func tapKey(_ key: KeyBar.Key) {
        switch key {
        case .modifier(let m):
            if let i = sticky.firstIndex(of: m) { sticky.remove(at: i) } else { sticky.append(m) }
            keyBar.showHeld(sticky)
        case .key(let k): press(k)
        }
    }

    /// One key, wrapped in any held modifiers (released after it).
    private func press(_ key: VNCKeyCode) {
        guard let c = session?.connection else { return }
        sticky.forEach { c.keyDown($0) }
        c.keyDown(key)
        c.keyUp(key)
        sticky.reversed().forEach { c.keyUp($0) }
        if !sticky.isEmpty {
            sticky = []
            keyBar.showHeld(sticky)
        }
    }
}

/// Keys the iOS keyboard lacks. Modifiers hold for the next key.
final class KeyBar: UIInputView {
    enum Key { case modifier(VNCKeyCode), key(VNCKeyCode) }
    private let onKey: (Key) -> Void
    private var modifierButtons: [(VNCKeyCode, UIButton)] = []

    init(onKey: @escaping (Key) -> Void) {
        self.onKey = onKey
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        let items: [(String, Key)] = [
            ("esc", .key(.escape)), ("tab", .key(.tab)),
            ("⌃", .modifier(.control)), ("⌥", .modifier(.optionForARD)), ("⌘", .modifier(.commandForARD)),
            ("←", .key(.leftArrow)), ("↑", .key(.upArrow)), ("↓", .key(.downArrow)), ("→", .key(.rightArrow)),
        ]
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (title, key) in items {
            var cfg = UIButton.Configuration.gray()
            cfg.title = title
            cfg.baseForegroundColor = .label
            let b = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.onKey(key) })
            b.accessibilityLabel = Self.spoken(title)
            if case .modifier(let m) = key { modifierButtons.append((m, b)) }
            stack.addArrangedSubview(b)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func showHeld(_ held: [VNCKeyCode]) {
        for (m, b) in modifierButtons {
            var cfg = held.contains(m) ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
            cfg.title = b.configuration?.title
            cfg.baseForegroundColor = held.contains(m) ? .black : .label
            b.configuration = cfg
        }
    }

    private static func spoken(_ t: String) -> String {
        ["esc": "Escape", "tab": "Tab", "⌃": "Control", "⌥": "Option", "⌘": "Command",
         "←": "Left arrow", "↑": "Up arrow", "↓": "Down arrow", "→": "Right arrow"][t] ?? t
    }
}
