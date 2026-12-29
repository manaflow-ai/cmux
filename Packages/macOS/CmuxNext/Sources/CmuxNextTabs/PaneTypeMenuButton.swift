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

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let style: TabTrailingButtons
        let inline: Bool
        let scale: CGFloat
        let splitCornerRadius: CGFloat
        let cornerCurve: CALayerCornerCurve
        let lean: CGFloat
        let half: CGFloat
        let rise: CGFloat
    }

    private struct ThemeKey: Equatable {
        let stroke: ColorKey
        let fill: ColorKey?
        let lineWidth: CGFloat
    }

    /// The `plates` look (before 2026-11-07): an SF Symbol on a rounded plate, made the first time that style lays out
    /// (every pane's strip has a chooser, and the other styles draw the chevron as a layer).
    private var glyph: TitlebarBandButton?
    let fillLayer = CALayer()
    let chevronLayer = CAShapeLayer()
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    var onLayoutRebuild: (@MainActor () -> Void)?
    var onUpdateColors: (@MainActor () -> Void)?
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
        chevronLayer.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull()]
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
        let scale = window?.backingScaleFactor ?? 2
        let splitCornerRadius = style == .split ? PlusButtonLook.splitCornerRadius : 0
        let cornerCurve = style == .split ? Metrics.tabCornerCurve : .circular
        // The split look's ⌄ leans half a step toward its + (NewTabButtonView leans the + back).
        let lean = style == .split && !inline ? Metrics.space1 / 2 : 0
        let half = PlusButtonLook.chevronHalfWidth
        let rise = PlusButtonLook.chevronRise
        let key = LayoutKey(bounds: bounds, style: style, inline: inline, scale: scale,
                            splitCornerRadius: splitCornerRadius, cornerCurve: cornerCurve,
                            lean: lean, half: half, rise: rise)
        if appliedLayoutKey != key || chevronLayer.path == nil {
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
            let glyphHidden = !plates || inline
            if glyph?.isHidden != glyphHidden { glyph?.isHidden = glyphHidden }
            if glyph?.frame != bounds { glyph?.frame = bounds }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let chevronHidden = plates && !inline
            if chevronLayer.isHidden != chevronHidden { chevronLayer.isHidden = chevronHidden }
            // In `.split` compact mode, ⌄ still paints its trailing half-rounded fill while `+` trims its trailing fill to meet it.
            let fillHidden = plates || (inline && style != .split)
            if fillLayer.isHidden != fillHidden { fillLayer.isHidden = fillHidden }
            if chevronLayer.contentsScale != scale { chevronLayer.contentsScale = scale }
            if chevronLayer.frame != bounds { chevronLayer.frame = bounds }
            // Circles: one diameter for the +, the ⌄ and the ⋮ (the +'s square side), centered on the glyph. Split: the
            // whole segment, with the group's trailing corners rounded (the + rounds the leading ones).
            let side = min(bounds.width, bounds.height)
            if style == .split {
                if fillLayer.frame != bounds { fillLayer.frame = bounds }
                if fillLayer.cornerRadius != splitCornerRadius { fillLayer.cornerRadius = splitCornerRadius } // the +'s corner: one control, a tab's roundness
                if fillLayer.cornerCurve != cornerCurve { fillLayer.cornerCurve = cornerCurve }
                let corners: CACornerMask = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
                if fillLayer.maskedCorners != corners { fillLayer.maskedCorners = corners }
            } else {
                let fillFrame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
                if fillLayer.frame != fillFrame { fillLayer.frame = fillFrame }
                let circleRadius = side / 2 // radius-allow: the opt-in circle hover look (ChromeHoverStyle.circle)
                if fillLayer.cornerRadius != circleRadius { fillLayer.cornerRadius = circleRadius }
                if fillLayer.cornerCurve != cornerCurve { fillLayer.cornerCurve = cornerCurve }
                if fillLayer.maskedCorners != PlusButtonLook.allCorners { fillLayer.maskedCorners = PlusButtonLook.allCorners }
            }
            let center = CGPoint(x: ((bounds.midX - lean) * scale).rounded() / scale, y: (bounds.midY * scale).rounded() / scale)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center.x - half, y: center.y - rise / 2))
            path.addLine(to: CGPoint(x: center.x, y: center.y + rise / 2))
            path.addLine(to: CGPoint(x: center.x + half, y: center.y - rise / 2))
            chevronLayer.path = path
            CATransaction.commit()
            appliedLayoutKey = key
            onLayoutRebuild?()
        }
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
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
        performWithTheme {
            let stroke = PlusButtonLook.glyphInk(hovering: hovering, pressed: pressed)
            let lineWidth = Metrics.addGlyphLineWidth
            let fill: NSColor? = switch style {
            case .circles: ChromeHover.fillColor(.init(hovering: hovering, pressed: pressed))
            case .split:
                PlusButtonLook.fill(.init(hovering: hovering, pressed: pressed, siblingHovered: siblingHovered),
                                    hoverStyle: .plate, segment: .leading)
            case .plates, .glyphs, .merged: nil
            }
            let key: ThemeKey?
            if let strokeKey = ColorKey(stroke) {
                if let fill {
                    key = ColorKey(fill).map { ThemeKey(stroke: strokeKey, fill: $0, lineWidth: lineWidth) }
                } else {
                    key = ThemeKey(stroke: strokeKey, fill: nil, lineWidth: lineWidth)
                }
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevronLayer.strokeColor = stroke.cgColor
            if chevronLayer.lineWidth != lineWidth { chevronLayer.lineWidth = lineWidth }
            fillLayer.backgroundColor = fill?.cgColor
            CATransaction.commit()
            appliedThemeKey = key
            onUpdateColors?()
        }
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
