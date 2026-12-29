import AppKit
import CmuxNextDesign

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
final class AddDevicePlatformButton: ClickableButton {
    private let selected: Bool
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?
    private(set) var cachedTitleKey: (title: String, font: NSFont, color: NSColor)?
    private(set) var cachedIntrinsicWidth: (title: String, font: NSFont, width: CGFloat)?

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

    override var title: String {
        didSet {
            cachedTitleKey = nil
            cachedIntrinsicWidth = nil
        }
    }

    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { applyTheme() } } }

    override var intrinsicContentSize: NSSize {
        let font = Typography.cardButton
        let currentTitle = title
        if let cached = cachedIntrinsicWidth, cached.title == currentTitle, cached.font == font {
            return NSSize(width: cached.width, height: 26)
        }
        let size = attributedTitle.size()
        let width = ceil(size.width) + 20
        cachedIntrinsicWidth = (currentTitle, font, width)
        return NSSize(width: width, height: 26)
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
            let buttonFont = Typography.cardButton
            let currentTitle = title
            if cachedTitleKey?.title != currentTitle || cachedTitleKey?.font != buttonFont || cachedTitleKey?.color != textColor {
                let sizeChanged = cachedTitleKey?.title != currentTitle || cachedTitleKey?.font != buttonFont
                cachedTitleKey = (currentTitle, buttonFont, textColor)
                if sizeChanged { cachedIntrinsicWidth = nil }
                attributedTitle = NSAttributedString(string: currentTitle, attributes: [
                    .font: buttonFont,
                    .foregroundColor: textColor,
                ])
            }
        }
    }
}
