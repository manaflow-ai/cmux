import AppKit
import CmuxNextDesign

/// Settings Phase 1 grouped card container with 1-device-pixel hairline dividers between rows.
@MainActor
final class AddDeviceActionCard: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedThemeKey: Equatable {
        let isDark: Bool
        let contrast: Bool
        let hairline: CGFloat
        let cornerRadius: CGFloat
        let ink: ColorKey
        let separator: ColorKey
    }

    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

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
        let hairline = addDeviceHairline(in: window)
        let cornerRadius = Metrics.insetCornerRadius // radius-allow: grouped action card container, not a button
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            let separator = Palette.separator
            let key: AppliedThemeKey?
            if let inkKey = ColorKey(ink), let separatorKey = ColorKey(separator) {
                key = AppliedThemeKey(isDark: isDark, contrast: contrast, hairline: hairline,
                                      cornerRadius: cornerRadius, ink: inkKey, separator: separatorKey)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key, layer?.backgroundColor != nil { return }
            layer?.cornerRadius = cornerRadius // radius-allow: grouped action card container, not a button
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
            layer?.borderWidth = contrast ? 1 : hairline
            layer?.borderColor = contrast ? ink.withAlphaComponent(0.4).cgColor : separator.cgColor
            appliedThemeKey = key
            onApplyTheme?()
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

    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedThemeKey: Equatable {
        let isDark: Bool
        let hairline: CGFloat
        let cornerRadius: CGFloat
        let baseFill: ColorKey
        let baseBorder: ColorKey
        let dotColor: ColorKey
    }

    private let tone: Tone
    private let dot = NSView()
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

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
        let hairline = addDeviceHairline(in: window)
        let cornerRadius = Metrics.insetCornerRadius // radius-allow: status banner container, not a button
        performWithTheme {
            let baseFill: NSColor
            let baseBorder: NSColor
            let dotColor: NSColor
            switch tone {
            case .danger:
                let danger = Palette.danger
                baseFill = danger
                baseBorder = danger
                dotColor = danger
            case .success:
                baseFill = Palette.sheetText(.primary)
                baseBorder = Palette.separator
                dotColor = Palette.success
            case .neutral:
                baseFill = Palette.sheetText(.primary)
                baseBorder = Palette.separator
                dotColor = Palette.sheetText(.tertiary)
            }
            let key: AppliedThemeKey?
            if let fillKey = ColorKey(baseFill), let borderKey = ColorKey(baseBorder), let dotKey = ColorKey(dotColor) {
                key = AppliedThemeKey(isDark: isDark, hairline: hairline, cornerRadius: cornerRadius,
                                      baseFill: fillKey, baseBorder: borderKey, dotColor: dotKey)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key, layer?.backgroundColor != nil { return }
            layer?.cornerRadius = cornerRadius // radius-allow: status banner container, not a button
            layer?.cornerCurve = .continuous
            layer?.borderWidth = hairline
            dot.layer?.cornerRadius = 3.5 // radius-allow: circular status indicator dot, not a button
            switch tone {
            case .danger:
                layer?.backgroundColor = baseFill.withAlphaComponent(isDark ? 0.12 : 0.08).cgColor
                layer?.borderColor = baseBorder.withAlphaComponent(isDark ? 0.30 : 0.24).cgColor
                dot.layer?.backgroundColor = dotColor.cgColor
            case .success, .neutral:
                layer?.backgroundColor = baseFill.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
                layer?.borderColor = baseBorder.cgColor
                dot.layer?.backgroundColor = dotColor.cgColor
            }
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}
