import AppKit
import CmuxNextDesign
import QuartzCore

/// The pane-type chooser (⌄) beside the tab bar's +.
///
/// The pane strip handles pointer events; accessibility invokes the same menu directly.
/// Keep NSButton's click simulation out of AXPress: a popup is open on press, not on release.
/// Its look follows ``TabTrailingButtons``: in every style but `plates` it draws its chevron as the +'s stroke (one
/// weight, one ink) and shows hover as the + does (Lawrence 2026-11-07: the square grey block behind it).
final class PaneTypeMenuButton: NSView {
    /// The `plates` look (before 2026-11-07): an SF Symbol on a rounded plate, made the first time that style lays out
    /// (every pane's strip has a chooser, and the other styles draw the chevron as a layer).
    private var glyph: TitlebarBandButton?
    private static let fillActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull()]
    private static let chevronActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull()]
    let fillLayer = CALayer()
    let chevronLayer = CAShapeLayer()
    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let style: TabTrailingButtons
        let inline: Bool
        let scale: CGFloat
        let splitCornerRadius: CGFloat
        let tabCornerCurve: CALayerCornerCurve
        let lean: CGFloat
        let chevronHalfWidth: CGFloat
        let chevronRise: CGFloat
    }
    struct AppliedColors: Equatable {
        let stroke: CGColor
        let fill: CGColor?
        let lineWidth: CGFloat
    }
    private var lastLayoutKey: LayoutKey?
    private(set) var appliedColors: AppliedColors?
    private lazy var pointer = PointerHover(self) { [weak self] hovering in
        self?.updateColors()
        self?.onHoverChange?(hovering)
    }
    /// The pointer came onto (true) or left (false) the ⌄.
    var onHoverChange: ((Bool) -> Void)?
    /// The + beside it is under the pointer (the split look's shared hover).
    var siblingHovered = false {
        didSet { if oldValue != siblingHovered { updateColors() } }
    }
    var onPress: (() -> Void)?
    /// VoiceOver moved its focus onto (true) or off (false) the chooser.
    var onAccessibilityFocus: ((Bool) -> Void)?
    var isHighlighted = false {
        didSet {
            guard isHighlighted != oldValue else { return }
            glyph?.isHighlighted = isHighlighted
            glyph?.hover.state.pressed = isHighlighted
            updateColors()
        }
    }
    /// The trailing controls' shared look.
    var style: TabTrailingButtons = TabTunables.effectiveTrailingButtons {
        didSet {
            guard style != oldValue else { return }
            needsLayout = true
            updateColors()
        }
    }
    /// Drawn inside the +'s box (``NewTabChooserInPlus``): the bare ⌄, centered, the + painting the hover.
    var inline = false {
        didSet { if oldValue != inline { needsLayout = true } }
    }
    /// Strip-driven hover so gliding from + onto ⌄ keeps reveal alive atomically with zero gap.
    var stripHovered = false {
        didSet {
            guard oldValue != stripHovered else { return }
            updateColors()
            onHoverChange?(isHovered)
        }
    }
    /// Whether the pointer is over it (the strip's synchronous hover or the shared ``PointerHover``).
    var isHovered: Bool { stripHovered || pointer.isHovering }

    func syncPointerHover() { pointer.refresh() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        fillLayer.cornerCurve = .circular
        fillLayer.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull()]
        chevronLayer.fillColor = nil
        chevronLayer.lineCap = .round
        chevronLayer.lineJoin = .round
        chevronLayer.actions = Self.chevronActions
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(chevronLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(Strings.axNewTab)
        setAccessibilityIdentifier("cmux.tabs.newTabMenu")
        themedToolTip = Strings.axNewTab
        pointer.isHoverable = { [weak self] in
            guard let self else { return false }
            return self.alphaValue > 0 || !TabTunables.chevronOnHover.value
        }
        pointer.refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let plates = style == .plates
        if plates, glyph == nil {
            let made = TitlebarBandButton(symbol: "chevron.down")
            // The add buttons' size class: the chevron spans about the +'s width beside it.
            made.symbolPointSize = { Metrics.addMenuChevronPointSize }
            made.setAccessibilityElement(false)
            (made.isHighlighted, made.hover.state.pressed) = (isHighlighted, isHighlighted)
            addSubview(made)
            glyph = made
        }
        if let glyph {
            let hideGlyph = !plates || inline
            if glyph.isHidden != hideGlyph { glyph.isHidden = hideGlyph }
            if glyph.frame != bounds { glyph.frame = bounds }
        }
        let scale = window?.backingScaleFactor ?? 2
        // The split look's ⌄ leans half a step toward its + (NewTabButtonView leans the + back).
        let lean = style == .split && !inline ? Metrics.space1 / 2 : 0
        let half = PlusButtonLook.chevronHalfWidth, rise = PlusButtonLook.chevronRise
        let splitCornerRadius = style == .split ? PlusButtonLook.splitCornerRadius : 0
        let tabCornerCurve = style == .split ? Metrics.tabCornerCurve : .circular
        let layoutKey = LayoutKey(bounds: bounds, style: style, inline: inline, scale: scale,
                                  splitCornerRadius: splitCornerRadius, tabCornerCurve: tabCornerCurve,
                                  lean: lean, chevronHalfWidth: half, chevronRise: rise)
        if lastLayoutKey != layoutKey || chevronLayer.path == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevronLayer.isHidden = plates && !inline
            // In `.split` compact mode, ⌄ still paints its trailing half-rounded fill while `+` trims its trailing fill to meet it.
            fillLayer.isHidden = plates || (inline && style != .split)
            chevronLayer.contentsScale = scale
            chevronLayer.frame = bounds
            // Circles: one diameter for the +, the ⌄ and the ⋮ (the +'s square side), centered on the glyph. Split: the
            // whole segment, with the group's trailing corners rounded (the + rounds the leading ones).
            let side = min(bounds.width, bounds.height)
            if style == .split {
                fillLayer.frame = bounds
                fillLayer.cornerRadius = splitCornerRadius // the +'s corner: one control, a tab's roundness
                fillLayer.cornerCurve = tabCornerCurve
                fillLayer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            } else {
                fillLayer.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
                fillLayer.cornerRadius = side / 2 // radius-allow: the opt-in circle hover look (ChromeHoverStyle.circle)
                fillLayer.maskedCorners = PlusButtonLook.allCorners
            }
            let center = CGPoint(x: ((bounds.midX - lean) * scale).rounded() / scale, y: (bounds.midY * scale).rounded() / scale)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center.x - half, y: center.y - rise / 2))
            path.addLine(to: CGPoint(x: center.x, y: center.y + rise / 2))
            path.addLine(to: CGPoint(x: center.x + half, y: center.y - rise / 2))
            chevronLayer.path = path
            CATransaction.commit()
            lastLayoutKey = layoutKey
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    private func updateColors() {
        let hovering = isHovered, pressed = isHighlighted
        let next: AppliedColors = performWithTheme {
            let stroke = PlusButtonLook.glyphInk(hovering: hovering, pressed: pressed).cgColor
            let fill: CGColor? = switch style {
            case .circles: ChromeHover.fillColor(.init(hovering: hovering, pressed: pressed))?.cgColor
            case .split:
                PlusButtonLook.fill(.init(hovering: hovering, pressed: pressed, siblingHovered: siblingHovered),
                                    hoverStyle: .plate, segment: .leading)?.cgColor
            case .plates, .glyphs, .merged: nil
            }
            return AppliedColors(stroke: stroke, fill: fill, lineWidth: Metrics.addGlyphLineWidth)
        }
        guard appliedColors != next else { return }
        appliedColors = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chevronLayer.strokeColor = next.stroke
        chevronLayer.lineWidth = next.lineWidth
        fillLayer.backgroundColor = next.fill
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool { accessibilityPerformPress() }

    override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        super.setAccessibilityFocused(accessibilityFocused)
        onAccessibilityFocus?(accessibilityFocused)
    }
}
