import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Inline editable Chief name header control, drawn as Messages' info panel draws a contact's name:
/// - At rest: the bold name alone, centered beneath the avatar.
/// - On hover: a rounded pill fill tight around the name, and a pencil outside it on the trailing
///   side. The button keeps an empty pencil-wide margin on its leading side too, so the name and its
///   pill keep their center (Lucas 2026-12-08: the pill padded for the pencil looked off center).
/// - On click (or ``setEditing(_:)``): swaps seamlessly in place with a centered continuous-rounded
///   editor pill wrapping `nameField` with zero vertical layout shift; clicking anywhere outside the
///   editor pill commits and exits edit mode.
@MainActor
final class HomeChiefNameControl: NSView {
    static let height: CGFloat = 30
    static let pillHeight: CGFloat = 28
    static let editorHeight: CGFloat = 30
    static let editorWidth: CGFloat = 196
    static let pencilGap: CGFloat = 5
    static let pencilSide: CGFloat = 13
    static let pillPadding: CGFloat = 8
    /// The pencil and its gap, outside the pill: kept empty on the leading side too, so the name centers.
    static var pencilMargin: CGFloat { pencilGap + pencilSide }
    /// The name's face: the heading size, bold, as Messages' info panel names a contact.
    static var font: NSFont { Typography.system(size: TypeScale.heading, weight: TypeScale.emphasis) }

    let nameBox: ThemedFieldBox
    let displayButton: PillButton
    var onClickOutside: () -> Void = {}
    struct EditorLayerState: Equatable {
        let cornerRadius: CGFloat
        let backgroundColor: CGColor
        let borderColor: CGColor
        let borderWidth: CGFloat
    }
    private let editorPill = NSView()
    private var outsideClickMonitor: Any?
    private(set) var isEditing = false
    private(set) var appliedEditorLayerState: EditorLayerState?

    init(field: ThemedTextField, target: AnyObject? = nil, action: Selector) {
        nameBox = ThemedFieldBox(field: field, height: Self.pillHeight, drawsChrome: false)
        displayButton = PillButton(target: target, action: action)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        editorPill.wantsLayer = true
        editorPill.layer?.cornerRadius = Metrics.buttonCornerRadius
        editorPill.layer?.cornerCurve = .continuous
        editorPill.layer?.masksToBounds = true
        editorPill.translatesAutoresizingMaskIntoConstraints = false
        editorPill.isHidden = true
        editorPill.addSubview(nameBox)

        addSubview(displayButton)
        addSubview(editorPill)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            displayButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            displayButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            displayButton.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            editorPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            editorPill.centerYAnchor.constraint(equalTo: centerYAnchor),
            editorPill.widthAnchor.constraint(equalToConstant: Self.editorWidth),
            editorPill.heightAnchor.constraint(equalToConstant: Self.editorHeight),
            nameBox.leadingAnchor.constraint(equalTo: editorPill.leadingAnchor, constant: 8),
            nameBox.trailingAnchor.constraint(equalTo: editorPill.trailingAnchor, constant: -8),
            nameBox.centerYAnchor.constraint(equalTo: editorPill.centerYAnchor),
        ])
        applyEditorTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setTitle(_ name: String) {
        displayButton.setTitle(name)
    }

    func setEditing(_ editing: Bool) {
        guard isEditing != editing else { return }
        isEditing = editing
        displayButton.isHidden = editing
        editorPill.isHidden = !editing
        if editing {
            applyEditorTheme()
            installOutsideClickMonitor()
        } else {
            removeOutsideClickMonitor()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            removeOutsideClickMonitor()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyEditorTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyEditorTheme()
    }

    private func applyEditorTheme() {
        let radius = Metrics.buttonCornerRadius
        performWithTheme {
            let bg = ChromeHover.raisedHoverFill.cgColor
            let bc = Palette.textSecondary.withAlphaComponent(0.32).cgColor
            let state = EditorLayerState(cornerRadius: radius, backgroundColor: bg, borderColor: bc, borderWidth: 1)
            guard appliedEditorLayerState != state else { return }
            appliedEditorLayerState = state
            if editorPill.layer?.cornerRadius != radius { editorPill.layer?.cornerRadius = radius }
            if editorPill.layer?.backgroundColor != bg { editorPill.layer?.backgroundColor = bg }
            if editorPill.layer?.borderColor != bc { editorPill.layer?.borderColor = bc }
            if editorPill.layer?.borderWidth != 1 { editorPill.layer?.borderWidth = 1 }
        }
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isEditing, let window = self.window, event.window === window else { return event }
            let point = self.editorPill.convert(event.locationInWindow, from: nil)
            if !self.editorPill.bounds.contains(point) {
                self.onClickOutside()
            }
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    /// The clickable name; its pill and pencil show on hover.
    @MainActor
    final class PillButton: HomeChiefCardButton {
        struct LayerState: Equatable {
            let cornerRadius: CGFloat
            let backgroundColor: CGColor?
            let tintColor: CGColor
            let pencilAlpha: CGFloat
        }
        let pillView = NSView()
        private let label = ThemedLabel(labelWithString: "")
        private let pencil = NSImageView()
        private(set) var appliedLayerState: LayerState?

        init(target: AnyObject? = nil, action: Selector) {
            super.init(cornerRadius: Metrics.buttonCornerRadius)
            self.target = target
            self.action = action
            title = ""
            themedToolTip = HomeEngineStrings.renameChief
            pillView.wantsLayer = true
            pillView.layer?.cornerRadius = Metrics.buttonCornerRadius
            pillView.layer?.cornerCurve = .continuous
            pillView.translatesAutoresizingMaskIntoConstraints = false
            label.font = HomeChiefNameControl.font
            label.ink = .primary
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            pillView.addSubview(label)
            pencil.image = NSImage.icon(.actionEdit, size: HomeChiefNameControl.pencilSide)
            pencil.imageScaling = .scaleProportionallyDown
            pencil.setAccessibilityElement(false)
            pencil.translatesAutoresizingMaskIntoConstraints = false
            addSubview(pillView)
            addSubview(pencil)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: HomeChiefNameControl.pillHeight),
                pillView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HomeChiefNameControl.pencilMargin),
                pillView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -HomeChiefNameControl.pencilMargin),
                pillView.topAnchor.constraint(equalTo: topAnchor),
                pillView.bottomAnchor.constraint(equalTo: bottomAnchor),
                label.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: HomeChiefNameControl.pillPadding),
                label.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -HomeChiefNameControl.pillPadding),
                label.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
                pencil.leadingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: HomeChiefNameControl.pencilGap),
                pencil.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
                pencil.widthAnchor.constraint(equalToConstant: HomeChiefNameControl.pencilSide),
                pencil.heightAnchor.constraint(equalToConstant: HomeChiefNameControl.pencilSide),
            ])
            applyTheme()
        }

        func setTitle(_ name: String) {
            let a11y = name.isEmpty ? HomeEngineStrings.renameChief : "\(name), \(HomeEngineStrings.renameChief)"
            if label.stringValue == name, accessibilityLabel() == a11y { return }
            if label.stringValue != name { label.stringValue = name }
            setAccessibilityLabel(a11y)
            invalidateIntrinsicContentSize()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(convert(point, from: superview)) ? self : nil
        }

        override var focusRingMaskBounds: NSRect { pillView.frame }

        override func drawFocusRingMask() {
            let rect = pillView.frame
            guard rect.width > 0, rect.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
            let radius = max(0, min(Metrics.buttonCornerRadius, min(rect.width, rect.height) / 2))
            if radius > 0 {
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        }

        override func applyTheme() {
            let radius = Metrics.buttonCornerRadius
            performWithTheme {
                // The bold name alone at rest; the pill and pencil show on hover, deeper on press.
                let fill: NSColor? = if isPressed {
                    Palette.pressedFill
                } else if isHovering && DesignSettings.shared.showsHoverFills {
                    Palette.hoverFill
                } else {
                    nil
                }
                let bg = fill?.cgColor
                let tint = Palette.textSecondary
                let alpha: CGFloat = isHovering || isPressed ? 1 : 0
                let state = LayerState(cornerRadius: radius, backgroundColor: bg, tintColor: tint.cgColor, pencilAlpha: alpha)
                guard appliedLayerState != state else { return }
                appliedLayerState = state
                if layer?.backgroundColor != nil { layer?.backgroundColor = nil }
                if pillView.layer?.cornerRadius != radius { pillView.layer?.cornerRadius = radius }
                if pillView.layer?.backgroundColor != bg { pillView.layer?.backgroundColor = bg }
                if pencil.contentTintColor != tint { pencil.contentTintColor = tint }
                if pencil.alphaValue != alpha { pencil.alphaValue = alpha }
            }
        }
    }
}

/// Handles Return (commit + exit inline edit), Escape (cancel edit without dismissing popover),
/// and end-of-editing for the V3 inline Chief name field.
@MainActor
final class HomeChiefNameFieldDelegate: NSObject, NSTextFieldDelegate {
    var onReturn: () -> Void = {}
    var onCancel: () -> Void = {}
    var onEndEditing: () -> Void = {}

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onReturn()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        onEndEditing()
    }
}
