import AppKit
import CmuxNextDesign

/// Settings Phase 1 grouped card container with 1-device-pixel hairline dividers between rows.
@MainActor
final class AddDeviceActionCard: NSView {
    struct LayerState: Equatable {
        let cornerRadius: CGFloat
        let backgroundColor: CGColor
        let borderWidth: CGFloat
        let borderColor: CGColor
    }
    private(set) var appliedLayerState: LayerState?

    init(rows: [NSView], width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = AddDeviceHairline()
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    private func applyTheme() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let isDark = themeTokens.isDark
        let radius = Metrics.insetCornerRadius // radius-allow: grouped action card container, not a button
        let borderWidth = contrast ? 1 : addDeviceHairline(in: window)
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            let bg = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
            let border = contrast ? ink.withAlphaComponent(0.4).cgColor : Palette.separator.cgColor
            let state = LayerState(cornerRadius: radius, backgroundColor: bg, borderWidth: borderWidth, borderColor: border)
            guard appliedLayerState != state else { return }
            appliedLayerState = state
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            if layer?.cornerCurve != .continuous { layer?.cornerCurve = .continuous }
            if layer?.masksToBounds != true { layer?.masksToBounds = true }
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            if layer?.borderColor != border { layer?.borderColor = border }
        }
    }
}

/// Clean single-line interactive row with a trailing disclosure chevron for "Other ways".
@MainActor
final class AddDeviceActionRow: ClickableButton {
    struct LayerState: Equatable {
        let backgroundColor: CGColor
        let borderWidth: CGFloat
        let borderColor: CGColor?
    }
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var hasFocus = false { didSet { if hasFocus != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?
    private(set) var appliedLayerState: LayerState?

    init(title: String, accessibilityID: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        self.title = ""
        self.target = target
        self.action = action
        setAccessibilityLabel(title)
        setAccessibilityIdentifier(accessibilityID)

        let label = ThemedLabel(labelWithString: title)
        label.font = Typography.cardTitle
        label.themeColor = { addDeviceSheetInk(.primary) }
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityElement(false)

        let chevronConfig = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.caption, weight: TypeScale.emphasis)
        let chevronImage = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(chevronConfig)
        let chevron = ThemedImageView(image: chevronImage ?? NSImage())
        chevron.themeTint = { addDeviceSheetInk(.tertiary) }
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        chevron.setAccessibilityElement(false)

        addSubview(label)
        addSubview(chevron)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyTheme() } } }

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

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 || event.keyCode == 76 {
            performClick(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        performWithTheme {
            let bg = (isHighlighted ? Palette.pressedFill : hovering ? Palette.hoverFill : .clear).cgColor
            let bw: CGFloat = hasFocus ? 1.5 : 0
            let bc = hasFocus ? Palette.focusRing.cgColor : nil
            let state = LayerState(backgroundColor: bg, borderWidth: bw, borderColor: bc)
            guard appliedLayerState != state else { return }
            appliedLayerState = state
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderWidth != bw { layer?.borderWidth = bw }
            if layer?.borderColor != bc { layer?.borderColor = bc }
        }
    }
}

/// Quiet rounded status banner (success / danger / neutral) with a status dot.
@MainActor
final class AddDeviceStatusBanner: NSView {
    enum Tone { case neutral, success, danger }

    struct LayerState: Equatable {
        let cornerRadius: CGFloat
        let borderWidth: CGFloat
        let backgroundColor: CGColor
        let borderColor: CGColor
        let dotColor: CGColor
    }
    private let tone: Tone
    private let dot = NSView()
    private(set) var appliedLayerState: LayerState?

    init(text: String, tone: Tone, width: CGFloat) {
        self.tone = tone
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        dot.wantsLayer = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setAccessibilityElement(false)

        let label = ThemedLabel(wrappingLabelWithString: text)
        label.font = Typography.cardBody
        label.themeColor = { addDeviceSheetInk(.primary) }
        label.isSelectable = false
        label.preferredMaxLayoutWidth = width - 12 * 2 - 7 - 9
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dot)
        addSubview(label)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    private func applyTheme() {
        let isDark = themeTokens.isDark
        let radius = Metrics.insetCornerRadius // radius-allow: status banner container, not a button
        let borderWidth = addDeviceHairline(in: window)
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            let bg: CGColor
            let border: CGColor
            let dotColor: CGColor
            switch tone {
            case .danger:
                bg = Palette.danger.withAlphaComponent(isDark ? 0.12 : 0.08).cgColor
                border = Palette.danger.withAlphaComponent(isDark ? 0.30 : 0.24).cgColor
                dotColor = Palette.danger.cgColor
            case .success:
                bg = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
                border = Palette.separator.cgColor
                dotColor = Palette.success.cgColor
            case .neutral:
                bg = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
                border = Palette.separator.cgColor
                dotColor = Palette.sheetText(.tertiary).cgColor
            }
            let state = LayerState(cornerRadius: radius, borderWidth: borderWidth, backgroundColor: bg, borderColor: border, dotColor: dotColor)
            guard appliedLayerState != state else { return }
            appliedLayerState = state
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            if layer?.cornerCurve != .continuous { layer?.cornerCurve = .continuous }
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            if dot.layer?.cornerRadius != 3.5 { dot.layer?.cornerRadius = 3.5 } // radius-allow: circular status indicator dot, not a button
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderColor != border { layer?.borderColor = border }
            if dot.layer?.backgroundColor != dotColor { dot.layer?.backgroundColor = dotColor }
        }
    }
}
