import AppKit
import CmuxNextDesign
import QuartzCore

/// One color swatch in the group editor.
final class TabGroupSwatchView: NSView {
    let color: GroupColor
    var isChosen = false { didSet { if oldValue != isChosen { updateColors() } } }
    var onPick: ((GroupColor) -> Void)?
    struct SwatchGeometryKey: Equatable {
        let bounds: CGRect
        let inset: CGFloat
    }

    struct SwatchPaintState: Equatable {
        let fill: CGColor
        let border: CGColor
    }

    private static let noActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull()]
    private let fill = CALayer()
    private let ring = CALayer()
    private var isHovered = false { didSet { if oldValue != isHovered { updateColors() } } }
    private(set) var appliedSwatchGeometry: SwatchGeometryKey?
    private(set) var appliedPaintState: SwatchPaintState?
    private(set) var appliedAccessibilityChosen: Bool?

    init(color: GroupColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ring.borderWidth = Metrics.space1 * 0.75
        for sublayer in [ring, fill] {
            sublayer.actions = Self.noActions
            layer?.addSublayer(sublayer)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(color.localizedName)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let side = Metrics.iconSize + Metrics.space2
        return NSSize(width: side, height: side)
    }

    override func layout() {
        super.layout()
        let inset = Metrics.space1 + 1
        let key = SwatchGeometryKey(bounds: bounds, inset: inset)
        if appliedSwatchGeometry != key {
            let side = min(bounds.width, bounds.height)
            let outer = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            if ring.frame != outer { ring.frame = outer }
            let outerRadius = side / 2
            if ring.cornerRadius != outerRadius { ring.cornerRadius = outerRadius }
            let inner = outer.insetBy(dx: inset, dy: inset)
            if fill.frame != inner { fill.frame = inner }
            let innerRadius = inner.width / 2
            if fill.cornerRadius != innerRadius { fill.cornerRadius = innerRadius }
            appliedSwatchGeometry = key
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        performWithTheme {
            let fillColor = color.headerFill.cgColor
            let borderColor = (isChosen ? Palette.textPrimary : (isHovered ? Palette.separator : NSColor.clear)).cgColor
            let next = SwatchPaintState(fill: fillColor, border: borderColor)
            if appliedPaintState != next || fill.backgroundColor != fillColor || ring.borderColor != borderColor {
                if fill.backgroundColor != fillColor { fill.backgroundColor = fillColor }
                if ring.borderColor != borderColor { ring.borderColor = borderColor }
                appliedPaintState = next
            }
        }
        if appliedAccessibilityChosen != isChosen {
            setAccessibilityValue(isChosen ? 1 : 0)
            appliedAccessibilityChosen = isChosen
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?(color) }
    }

    override func accessibilityPerformPress() -> Bool {
        onPick?(color)
        return true
    }
}

/// A menu-like row in the group editor.
final class TabGroupEditorRow: NSView {
    var onPress: (() -> Void)?
    struct FillPaintState: Equatable {
        let color: CGColor?
        let hovered: Bool
    }

    private let label = ChromeLabel(labelWithString: "")
    private var isHovered = false { didSet { if oldValue != isHovered { updateColors(animated: window != nil) } } }
    private(set) var appliedTextColor: CGColor?
    private(set) var appliedFillPaintState: FillPaintState?

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonContainer(padding: Metrics.space5).childRadius
        layer?.cornerCurve = .continuous
        label.font = Typography.body
        label.stringValue = title
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Metrics.sidebarRowHeight),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var title: String {
        get { label.stringValue }
        set {
            guard label.stringValue != newValue else { return }
            label.stringValue = newValue
            setAccessibilityLabel(newValue)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors(animated: Bool = false) {
        performWithTheme {
            if let hostLayer = layer {
                let hovered = isHovered && DesignSettings.shared.showsHoverFills
                let targetFill = hovered ? Palette.hoverFill : nil
                let targetFillCG = targetFill?.cgColor
                let fillState = FillPaintState(color: targetFillCG, hovered: hovered)
                let liveFillMatches = targetFillCG == nil
                    ? (hostLayer.backgroundColor == nil || (hostLayer.backgroundColor?.alpha ?? 0) == 0)
                    : hostLayer.backgroundColor == targetFillCG
                if appliedFillPaintState != fillState || !liveFillMatches {
                    ChromeHover.paint(hostLayer, targetFill, animated: animated)
                    appliedFillPaintState = fillState
                }
            }
            let textColor = Palette.textPrimary
            let textColorCG = textColor.cgColor
            if appliedTextColor != textColorCG || label.textColor == nil {
                label.textColor = textColor
                appliedTextColor = textColorCG
            }
        }
    }

    override func layout() {
        super.layout()
        let nextRadius = Metrics.buttonContainer(padding: Metrics.space5).childRadius(fitting: bounds.size)
        if let hostLayer = layer, hostLayer.cornerRadius != nextRadius {
            hostLayer.cornerRadius = nextRadius
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}
