import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Inline editable Chief name header control for V3:
/// - At rest: always shows the subtle rounded pill fill behind the name + visible trailing pencil icon
///   inside the centered pill beneath the avatar.
/// - On hover: brightens the pill fill (`ChromeHover.raisedHoverFill`) and lifts the pencil ink.
/// - On click (or ``setEditing(_:)``): swaps seamlessly in place with a centered continuous-rounded
///   editor pill wrapping `nameField` with zero vertical layout shift; clicking anywhere outside the
///   editor pill commits and exits edit mode.
@MainActor
final class HomeChiefNameControl: NSView {
    static let height: CGFloat = 26
    static let pillHeight: CGFloat = 24
    static let editorHeight: CGFloat = 26
    static let editorWidth: CGFloat = 156
    static let pencilGap: CGFloat = 5
    static let pencilSide: CGFloat = 13

    let nameBox: ThemedFieldBox
    let displayButton: PillButton
    var onClickOutside: () -> Void = {}
    private let editorPill = NSView()
    private var outsideClickMonitor: Any?
    private(set) var isEditing = false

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
        editorPill.layer?.cornerRadius = Metrics.buttonCornerRadius
        performWithTheme {
            editorPill.layer?.backgroundColor = ChromeHover.raisedHoverFill.cgColor
            editorPill.layer?.borderColor = Palette.textSecondary.withAlphaComponent(0.32).cgColor
            editorPill.layer?.borderWidth = 1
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

    /// The clickable always-highlighted name pill + trailing pencil cue.
    @MainActor
    final class PillButton: HomeChiefCardButton {
        let pillView = NSView()
        private let label = ThemedLabel(labelWithString: "")
        private let pencil = NSImageView()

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
            label.font = Typography.system(size: TypeScale.field, weight: TypeScale.emphasis)
            label.ink = .primary
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            pillView.addSubview(label)
            pencil.image = NSImage.icon(.actionEdit, size: HomeChiefNameControl.pencilSide)
            pencil.imageScaling = .scaleProportionallyDown
            pencil.setAccessibilityElement(false)
            pencil.translatesAutoresizingMaskIntoConstraints = false
            pillView.addSubview(pencil)
            addSubview(pillView)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: HomeChiefNameControl.pillHeight),
                pillView.leadingAnchor.constraint(equalTo: leadingAnchor),
                pillView.trailingAnchor.constraint(equalTo: trailingAnchor),
                pillView.topAnchor.constraint(equalTo: topAnchor),
                pillView.bottomAnchor.constraint(equalTo: bottomAnchor),
                label.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 10),
                label.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
                pencil.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: HomeChiefNameControl.pencilGap),
                pencil.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -8),
                pencil.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
                pencil.widthAnchor.constraint(equalToConstant: HomeChiefNameControl.pencilSide),
                pencil.heightAnchor.constraint(equalToConstant: HomeChiefNameControl.pencilSide),
            ])
            applyTheme()
        }

        func setTitle(_ name: String) {
            label.stringValue = name
            setAccessibilityLabel(name.isEmpty ? HomeEngineStrings.renameChief : "\(name), \(HomeEngineStrings.renameChief)")
            invalidateIntrinsicContentSize()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(convert(point, from: superview)) ? self : nil
        }

        override var focusRingMaskBounds: NSRect { pillView.frame }

        override func drawFocusRingMask() {
            let radius = Metrics.buttonCornerRadius
            NSBezierPath(roundedRect: pillView.frame, xRadius: radius, yRadius: radius).fill()
        }

        override func applyTheme() {
            let radius = Metrics.buttonCornerRadius
            layer?.backgroundColor = nil
            pillView.layer?.cornerRadius = radius
            performWithTheme {
                // Always visible pill highlight at rest (Lucas feedback), brighter on hover, deeper on press.
                let fill: NSColor = if isPressed {
                    Palette.pressedFill
                } else if isHovering && DesignSettings.shared.showsHoverFills {
                    ChromeHover.raisedHoverFill
                } else {
                    Palette.hoverFill
                }
                pillView.layer?.backgroundColor = fill.cgColor
                pencil.contentTintColor = isHovering || isPressed ? Palette.textSecondary : Palette.textTertiary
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
