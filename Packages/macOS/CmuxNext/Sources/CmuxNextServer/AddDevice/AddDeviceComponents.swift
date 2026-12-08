public import AppKit
import CmuxNextDesign

/// One device pixel in `window` (1 pt on a 1x display).
@MainActor
func addDeviceHairline(in window: NSWindow?) -> CGFloat {
    1 / max(window?.backingScaleFactor ?? 2, 1)
}

/// theme-scoped
@MainActor
func addDeviceSheetInk(_ ink: ThemeInk) -> NSColor {
    Palette.sheetText(ink)
}

/// theme-scoped
@MainActor
func addDeviceDangerInk() -> NSColor {
    Palette.danger
}

/// theme-scoped
@MainActor
func addDeviceSuccessInk() -> NSColor {
    Palette.success
}

/// theme-scoped
@MainActor
func addDeviceAttentionInk() -> NSColor {
    Palette.attention
}

/// A 1-device-pixel hairline divider inside the Add a Device sheet.
@MainActor
final class AddDeviceHairline: NSView {
    private var heightConstraint: NSLayoutConstraint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        let height = heightAnchor.constraint(equalToConstant: 1)
        height.isActive = true
        heightConstraint = height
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
        heightConstraint?.constant = addDeviceHairline(in: window)
        performWithTheme {
            layer?.backgroundColor = Palette.separator.cgColor
        }
    }
}

/// Quiet icon-only button for the Add a Device header (Back chevron and Close x).
@MainActor
final class AddDeviceIconButton: ClickableButton {
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?

    init(symbol: String, accessibilityLabel: String, accessibilityID: String, side: CGFloat = 28,
         target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        title = ""
        let config = NSImage.SymbolConfiguration(pointSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        self.target = target
        self.action = action
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityIdentifier(accessibilityID)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { applyTheme() } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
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
            layer?.cornerRadius = Metrics.buttonCornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = (isHighlighted ? Palette.pressedFill : hovering ? Palette.hoverFill : .clear).cgColor
            contentTintColor = hovering || isHighlighted ? Palette.sheetText(.primary) : Palette.sheetText(.secondary)
        }
    }
}

/// Quiet translucent monospaced box holding a single-line copyable terminal command.
@MainActor
final class AddDeviceCommandWell: NSView {
    let field: NSTextField
    private var contrastObserver: (any NSObjectProtocol)?

    init(command: String, width: CGFloat, accessibilityID: String) {
        field = NSTextField(labelWithString: command)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        field.isEditable = false
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Typography.cardMonospaced(TypeScale.Base.detail)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityIdentifier(accessibilityID)
        field.themedToolTip = command

        addSubview(field)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let contrastObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(contrastObserver)
            self.contrastObserver = nil
        }
        if window != nil {
            contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyTheme() }
            }
        }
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
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            field.textColor = ink
            layer?.cornerRadius = Metrics.buttonCornerRadius // radius-allow: command well matches input box corners
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.055 : 0.035).cgColor
            layer?.borderWidth = contrast ? 1 : addDeviceHairline(in: window)
            layer?.borderColor = ink.withAlphaComponent(contrast ? 0.45 : (isDark ? 0.10 : 0.11)).cgColor
        }
    }
}

/// Settings Phase 1 grouped card container with 1-device-pixel hairline dividers between rows.
@MainActor
final class AddDeviceActionCard: NSView {
    private var contrastObserver: (any NSObjectProtocol)?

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
        if let contrastObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(contrastObserver)
            self.contrastObserver = nil
        }
        if window != nil {
            contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyTheme() }
            }
        }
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
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            layer?.cornerRadius = Metrics.insetCornerRadius // radius-allow: grouped action card container, not a button
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
            layer?.borderWidth = contrast ? 1 : addDeviceHairline(in: window)
            layer?.borderColor = contrast ? ink.withAlphaComponent(0.4).cgColor : Palette.separator.cgColor
        }
    }
}

/// Clean single-line interactive row with a trailing disclosure chevron for "Other ways".
@MainActor
final class AddDeviceActionRow: ClickableButton {
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var hasFocus = false { didSet { if hasFocus != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?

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
    override var isHighlighted: Bool { didSet { applyTheme() } }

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
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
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
            layer?.backgroundColor = (isHighlighted ? Palette.pressedFill : hovering ? Palette.hoverFill : .clear).cgColor
            layer?.borderWidth = hasFocus ? 1.5 : 0
            layer?.borderColor = hasFocus ? Palette.focusRing.cgColor : nil
        }
    }
}

/// Settings Phase 1 segmented pill picker for "Install on a new device" platforms.
@MainActor
final class AddDevicePlatformPicker: NSView {
    private let onSelect: (AddDevicePlatform) -> Void
    private var buttons: [AddDevicePlatformButton] = []

    init(selected: AddDevicePlatform, onSelect: @escaping (AddDevicePlatform) -> Void) {
        self.onSelect = onSelect
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.addDevice.platform")

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for (index, platform) in AddDevicePlatform.allCases.enumerated() {
            let segment = AddDevicePlatformButton(
                title: AddDeviceStrings.platform(platform),
                selected: platform == selected,
                tag: index,
                target: self,
                action: #selector(segmentPressed(_:))
            )
            buttons.append(segment)
            stack.addArrangedSubview(segment)
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func segmentPressed(_ sender: NSButton) {
        guard AddDevicePlatform.allCases.indices.contains(sender.tag) else { return }
        onSelect(AddDevicePlatform.allCases[sender.tag])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        let isDark = themeTokens.isDark
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            layer?.cornerRadius = Metrics.buttonContainer(padding: 2).outerRadius // radius-allow: segmented pill track container around platform buttons
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.06 : 0.055).cgColor
        }
    }
}

@MainActor
private final class AddDevicePlatformButton: ClickableButton {
    private let selected: Bool
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?

    init(title: String, selected: Bool, tag: Int, target: AnyObject?, action: Selector) {
        self.selected = selected
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        self.tag = tag
        self.target = target
        self.action = action
        self.title = title
        setAccessibilityLabel(title)
        setAccessibilityValue(selected ? 1 : 0)
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { applyTheme() } }

    override var intrinsicContentSize: NSSize {
        let size = attributedTitle.size()
        return NSSize(width: ceil(size.width) + 20, height: 26)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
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

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    private func applyTheme() {
        let isDark = themeTokens.isDark
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            let fill: NSColor = if isHighlighted {
                Palette.pressedFill
            } else if selected {
                ink.withAlphaComponent(isDark ? 0.14 : 0.09)
            } else if hovering {
                Palette.hoverFill
            } else {
                .clear
            }
            let textColor = selected || hovering ? ink : Palette.sheetText(.secondary)
            layer?.cornerRadius = Metrics.buttonCornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = fill.cgColor
            layer?.borderWidth = selected ? addDeviceHairline(in: window) : 0
            layer?.borderColor = selected ? Palette.separator.cgColor : nil
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: Typography.cardButton,
                .foregroundColor: textColor,
            ])
        }
    }
}

/// Quiet rounded status banner (success / danger / neutral) with a status dot.
@MainActor
final class AddDeviceStatusBanner: NSView {
    enum Tone { case neutral, success, danger }

    private let tone: Tone
    private let dot = NSView()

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
        performWithTheme {
            let ink = Palette.sheetText(.primary)
            layer?.cornerRadius = Metrics.insetCornerRadius // radius-allow: status banner container, not a button
            layer?.cornerCurve = .continuous
            layer?.borderWidth = addDeviceHairline(in: window)
            dot.layer?.cornerRadius = 3.5 // radius-allow: circular status indicator dot, not a button
            switch tone {
            case .danger:
                layer?.backgroundColor = Palette.danger.withAlphaComponent(isDark ? 0.12 : 0.08).cgColor
                layer?.borderColor = Palette.danger.withAlphaComponent(isDark ? 0.30 : 0.24).cgColor
                dot.layer?.backgroundColor = Palette.danger.cgColor
            case .success:
                layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
                layer?.borderColor = Palette.separator.cgColor
                dot.layer?.backgroundColor = Palette.success.cgColor
            case .neutral:
                layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.03 : 0.022).cgColor
                layer?.borderColor = Palette.separator.cgColor
                dot.layer?.backgroundColor = Palette.sheetText(.tertiary).cgColor
            }
        }
    }
}
