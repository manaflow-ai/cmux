import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A 1-device-pixel horizontal hairline divider (`Palette.separator`).
final class FeedbackHairlineView: NSView {
    private var heightConstraint: NSLayoutConstraint?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightConstraint = heightAnchor.constraint(equalToConstant: 0.5)
        heightConstraint?.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        heightConstraint?.constant = 1 / max(window?.backingScaleFactor ?? 2, 1)
        performWithTheme { layer?.backgroundColor = Palette.separator.cgColor }
    }
}

/// Wraps `sendButton` so clicking it while dimmed/disabled still notifies the composer (to focus Reply to when
/// feedback text is present but an email is missing), without clipping the button's own focus ring.
final class FeedbackSendButtonSlot: NSView {
    let button: CmuxDialogButtonView
    var onDisabledClick: (() -> Void)?

    init(button: CmuxDialogButtonView) {
        self.button = button
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }
        if !button.isEnabled { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return super.mouseDown(with: event) }
        if !button.isEnabled {
            onDisabledClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

/// Clickable "founders@cmux.com" text in the header that copies the email on click.
final class FeedbackFoundersButton: ClickableButton {
    struct TitleRenderKey: Equatable {
        let text: String
        let font: NSFont
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(text: String, font: NSFont, color: NSColor, appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            self.text = text
            self.font = font
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    var email: String {
        didSet {
            guard email != oldValue else { return }
            setAccessibilityLabel(email)
            applyColors()
        }
    }
    var showsCopied = false { didSet { if showsCopied != oldValue { applyColors() } } }
    private var isHovering = false { didSet { if isHovering != oldValue { applyColors() } } }
    private var tracking: NSTrackingArea?
    private var renderedTitleKey: FeedbackFoundersButton.TitleRenderKey?
    private var sizedTitle: (text: String, font: NSFont)?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { text, font, color in
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    init(email: String) {
        self.email = email
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(email)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    func applyColors() {
        var needsLayout = false
        performWithTheme {
            let text = showsCopied ? FeedbackStrings.copied : email
            let color = showsCopied || isHovering ? Palette.textSecondary : Palette.textTertiary
            let font = Typography.system(.default, size: 11.5 * Typography.userScale, weight: .regular)
            let key = FeedbackFoundersButton.TitleRenderKey(text: text, font: font, color: color, appearance: effectiveAppearance)
            if key == nil || renderedTitleKey != key || attributedTitle.string != text {
                attributedTitle = makeAttributedTitle(text, font, color)
                renderedTitleKey = key
            }
            if sizedTitle?.text != text || sizedTitle?.font != font {
                sizedTitle = (text, font)
                needsLayout = true
            }
        }
        if needsLayout { invalidateIntrinsicContentSize() }
    }
}

/// Borderless 28×28 close × button in the modal header.
final class FeedbackHeaderCloseButton: ClickableButton {
    private var isHovering = false { didSet { if isHovering != oldValue { applyColors() } } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        image = NSImage.icon(.actionClose, size: 11)
        imagePosition = .imageOnly
        title = ""
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(FeedbackStrings.close)
        toolTip = FeedbackStrings.close
        identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.close")
        let side = 28 * Typography.userScale
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
        ])
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyColors() } } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    func applyColors() {
        performWithTheme {
            layer?.cornerRadius = Metrics.buttonCornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = (isHighlighted ? Palette.pressedFill : isHovering ? Palette.hoverFill : .clear).cgColor
            contentTintColor = isHovering ? Palette.textPrimary : Palette.textSecondary
        }
    }
}

/// Bottom-left "Attach files" button matching the dialog buttons' height, radius, and proper icon tinting.
final class FeedbackAttachButton: ClickableButton {
    private let labelText: String
    private var isHovering = false { didSet { if isHovering != oldValue { applyColors() } } }
    private var hasFocus = false { didSet { if hasFocus != oldValue { applyColors() } } }
    private var tracking: NSTrackingArea?
    private var renderedTitleKey: FeedbackFoundersButton.TitleRenderKey?
    private var sizedFont: NSFont?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { text, font, color in
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    init(title: String) {
        self.labelText = title
        super.init(frame: .zero)
        image = NSImage.icon(.composerAttach, size: 13)
        imagePosition = .imageLeading
        imageHugsTitle = true
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(title)
        heightAnchor.constraint(equalToConstant: 26 * Typography.userScale).isActive = true
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isEnabled: Bool { didSet { if isEnabled != oldValue { applyColors() } } }
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyColors() } } }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { hasFocus = true }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { hasFocus = false }
        return resigned
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 18 * Typography.userScale, height: 26 * Typography.userScale)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    func applyColors() {
        performWithTheme {
            layer?.cornerRadius = Metrics.buttonCornerRadius
            layer?.cornerCurve = .continuous
            let bg: NSColor = if !isEnabled {
                Palette.hoverFill.withAlphaComponent(Palette.hoverFill.alphaComponent * 0.5)
            } else if isHighlighted {
                Palette.pressedFill
            } else if isHovering {
                Palette.selectionFill
            } else {
                Palette.hoverFill
            }
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = (hasFocus ? Palette.focusRing : .clear).cgColor
            layer?.borderWidth = hasFocus ? (NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1.5) : 0
            let ink = isEnabled ? (isHovering ? Palette.textPrimary : Palette.textSecondary) : Palette.textTertiary
            contentTintColor = ink
            let text = " " + labelText
            let font = Typography.cardMessage
            let titleColor = isEnabled ? Palette.textPrimary : Palette.textTertiary
            let key = FeedbackFoundersButton.TitleRenderKey(text: text, font: font, color: titleColor, appearance: effectiveAppearance)
            if key == nil || renderedTitleKey != key || attributedTitle.string != text {
                attributedTitle = makeAttributedTitle(text, font, titleColor)
                renderedTitleKey = key
            }
            if sizedFont != font {
                sizedFont = font
                invalidateIntrinsicContentSize()
            }
        }
    }
}

/// An attachment row's ×: removes that file.
final class FeedbackRemoveButton: ClickableButton {
    let attachmentID: UUID

    init(id: UUID, target: AnyObject, action: Selector) {
        attachmentID = id
        super.init(frame: .zero)
        image = NSImage.icon(.actionClose, size: 10)
        imagePosition = .imageOnly
        title = ""
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        self.target = target
        self.action = action
        setAccessibilityLabel(FeedbackStrings.removeAttachment)
        toolTip = FeedbackStrings.removeAttachment
        identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.remove")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
