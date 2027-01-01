import AppKit
import CmuxNextDesign

/// Settings Phase 1 segmented pill picker for "Install on a new device" platforms.
@MainActor
final class AddDevicePlatformPicker: NSView {
    private struct TrackKey: Equatable {
        let fill: AddDevicePlatformButton.ChannelKey
        let cornerRadius: CGFloat
    }

    private let onSelect: (AddDevicePlatform) -> Void
    private(set) var buttons: [AddDevicePlatformButton] = []
    private var appliedTrackKey: TrackKey?
    var onApplyTrackTheme: (@MainActor () -> Void)?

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
            guard let layer else {
                appliedTrackKey = nil
                return
            }
            let ink = Palette.sheetText(.primary)
            let fill = ink.withAlphaComponent(isDark ? 0.06 : 0.055)
            let radius = Metrics.buttonContainer(padding: 2).outerRadius // radius-allow: segmented pill track container around platform buttons
            let key = AddDevicePlatformButton.ChannelKey(fill, appearance: effectiveAppearance).map {
                TrackKey(fill: $0, cornerRadius: radius)
            }
            if let key, appliedTrackKey == key { return }
            layer.cornerRadius = radius
            layer.cornerCurve = .continuous
            layer.backgroundColor = fill.cgColor
            appliedTrackKey = key
            onApplyTrackTheme?()
        }
    }
}

@MainActor
final class AddDevicePlatformButton: ClickableButton {
    struct ChannelKey: Equatable {
        let red, green, blue, alpha: CGFloat
        init?(_ color: NSColor, appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    struct TitleRenderKey: Equatable {
        let title: String
        let font: NSFont
        let textColor: ChannelKey
    }

    private struct LayerStyleKey: Equatable {
        let fill: ChannelKey
        let borderColor: ChannelKey?
        let borderWidth: CGFloat
        let cornerRadius: CGFloat
    }

    private let selected: Bool
    private var hovering = false { didSet { if hovering != oldValue { applyTheme() } } }
    private var tracking: NSTrackingArea?
    private(set) var cachedTitleKey: TitleRenderKey?
    private var appliedLayerKey: LayerStyleKey?
    private(set) var cachedIntrinsicWidth: (title: String, font: NSFont, width: CGFloat)?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { title, font, color in
        NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
    }
    var measureTitleWidth: @MainActor (NSAttributedString) -> CGFloat = { ceil($0.size().width) }
    var onApplyLayerStyle: (@MainActor () -> Void)?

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
        let matchesRendered = cachedTitleKey?.title == currentTitle && cachedTitleKey?.font == font
        let width: CGFloat
        if matchesRendered, let cached = cachedIntrinsicWidth, cached.title == currentTitle, cached.font == font {
            width = cached.width
        } else {
            width = measureTitleWidth(attributedTitle) + 20
            if matchesRendered {
                cachedIntrinsicWidth = (currentTitle, font, width)
            }
        }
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

    func applyTheme() {
        let isDark = themeTokens.isDark
        performWithTheme {
            let appearance = effectiveAppearance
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
            let radius = Metrics.buttonCornerRadius
            let borderWidth = selected ? addDeviceHairline(in: window) : 0
            let borderColor: NSColor? = selected ? Palette.separator : nil

            if let layer {
                let layerKey: LayerStyleKey?
                if let fillKey = ChannelKey(fill, appearance: appearance) {
                    if let borderColor {
                        layerKey = ChannelKey(borderColor, appearance: appearance).map {
                            LayerStyleKey(fill: fillKey, borderColor: $0, borderWidth: borderWidth, cornerRadius: radius)
                        }
                    } else {
                        layerKey = LayerStyleKey(fill: fillKey, borderColor: nil, borderWidth: borderWidth, cornerRadius: radius)
                    }
                } else {
                    layerKey = nil
                }
                if layerKey == nil || appliedLayerKey != layerKey {
                    layer.cornerRadius = radius
                    layer.cornerCurve = .continuous
                    layer.backgroundColor = fill.cgColor
                    layer.borderWidth = borderWidth
                    layer.borderColor = borderColor?.cgColor
                    appliedLayerKey = layerKey
                    onApplyLayerStyle?()
                }
            } else {
                appliedLayerKey = nil
            }

            let buttonFont = Typography.cardButton
            let currentTitle = title
            let titleKey = ChannelKey(textColor, appearance: appearance).map {
                TitleRenderKey(title: currentTitle, font: buttonFont, textColor: $0)
            }
            let titleStringMismatch = attributedTitle.string != currentTitle
            if titleStringMismatch || titleKey == nil || cachedTitleKey != titleKey {
                let previousTitleKey = cachedTitleKey
                attributedTitle = makeAttributedTitle(currentTitle, buttonFont, textColor)
                cachedTitleKey = titleKey
                if titleStringMismatch || previousTitleKey?.title != currentTitle || previousTitleKey?.font != buttonFont {
                    cachedIntrinsicWidth = nil
                }
            }
        }
    }
}
