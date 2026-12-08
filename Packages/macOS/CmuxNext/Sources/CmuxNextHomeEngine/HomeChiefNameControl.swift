import AppKit
import CmuxNextDesign

/// Inline editable Chief name header control for V3:
/// - At rest: always shows the subtle rounded pill fill behind the name + visible trailing pencil icon
///   just outside the pill's right edge while the name pill stays dead-center beneath the avatar.
/// - On hover: brightens the pill fill (`ChromeHover.raisedHoverFill`) and lifts the pencil ink.
/// - On click (or ``setEditing(_:)``): swaps seamlessly in place with a centered ``ThemedFieldBox``
///   wrapping `nameField` with zero vertical layout shift.
@MainActor
final class HomeChiefNameControl: NSView {
    static let height: CGFloat = 26
    static let pillHeight: CGFloat = 24
    static let editorWidth: CGFloat = 180
    static let pencilGap: CGFloat = 5
    static let pencilSide: CGFloat = 12

    let nameBox: ThemedFieldBox
    let displayButton: PillButton
    private(set) var isEditing = false

    init(field: ThemedTextField, target: AnyObject? = nil, action: Selector) {
        nameBox = ThemedFieldBox(field: field, height: Self.pillHeight)
        displayButton = PillButton(target: target, action: action)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        nameBox.isHidden = true
        addSubview(displayButton)
        addSubview(nameBox)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            displayButton.pillView.centerXAnchor.constraint(equalTo: centerXAnchor),
            displayButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            displayButton.pillView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -44),
            nameBox.centerXAnchor.constraint(equalTo: centerXAnchor),
            nameBox.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameBox.widthAnchor.constraint(equalToConstant: Self.editorWidth),
        ])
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
        nameBox.isHidden = !editing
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
            pencil.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            pencil.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: TypeScale.regular)
            pencil.setAccessibilityElement(false)
            pencil.translatesAutoresizingMaskIntoConstraints = false
            addSubview(pillView)
            addSubview(pencil)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: HomeChiefNameControl.pillHeight),
                pillView.leadingAnchor.constraint(equalTo: leadingAnchor),
                pillView.topAnchor.constraint(equalTo: topAnchor),
                pillView.bottomAnchor.constraint(equalTo: bottomAnchor),
                label.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 9),
                label.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -9),
                label.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
                pencil.leadingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: HomeChiefNameControl.pencilGap),
                pencil.trailingAnchor.constraint(equalTo: trailingAnchor),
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
