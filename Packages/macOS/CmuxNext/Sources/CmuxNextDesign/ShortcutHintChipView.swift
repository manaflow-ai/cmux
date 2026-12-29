public import AppKit
import CmuxTheme

/// One modifier-hold shortcut hint (Cmd, Ctrl or Option held): a Liquid
/// Glass capsule (`NSGlassEffectView` through ``GlassPanelView``) with the
/// theme's glass tint (half again as strong as a panel's), so the chip takes
/// the theme's cast and the theme's primary text stays legible over it (Lawrence 2026-10-14: "liquid
/// glassy"). The material follows ``OverlayMaterial``: before macOS 26 the
/// same panel draws a blur with the tint and a hairline; under Reduce
/// Transparency the chip is the theme's opaque popup surface with a hairline
/// and a soft drop shadow. Click-through and hidden from accessibility.
@MainActor
public final class ShortcutHintChipView: NSView {
    /// How big a chip draws.
    public enum Size: Sendable {
        /// A row, tab or pane chip: classic's 10 pt sidebar pill.
        case standard
        /// A titlebar button's chip: classic's titlebar pill, 8 pt semibold SF Rounded at least 14 pt tall
        /// (classic `ShortcutHintPill` at `max(8, iconSize - 5)`, `titlebarShortcutHintHeight`).
        case titlebar
        /// ``titlebar`` with 4 pt side padding, for a titlebar row too tight for its chips (ultra compact under
        /// ⌥⌘, and ⌥⌘., wider than classic's ⌘[ and ⌘]).
        case titlebarTight

        var font: NSFont {
            switch self {
            case .standard: ShortcutHintChipView.font
            case .titlebar, .titlebarTight: Typography.system(.rounded, size: 8, weight: .semibold)
            }
        }

        var minimumHeight: CGFloat {
            switch self {
            case .standard: 0
            case .titlebar, .titlebarTight: 14
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .standard, .titlebar: 6
            case .titlebarTight: 4
            }
        }
    }

    private static let font = CheckedFont.resolve(size: 10) { .monospacedDigitSystemFont(ofSize: 10, weight: .semibold) }
    private static let verticalPadding: CGFloat = 2

    private var glass: GlassPanelView?
    private let fill = NSView()
    private let label = ChromeLabel(labelWithString: "")
    private let reduceTransparency: ReduceTransparency
    private var shadowPathCache = ShadowPathCache()
    private var cachedFittingSize: (text: String, size: Size, font: NSFont, result: NSSize)?
    struct LabelHeightKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }
    private(set) var cachedLabelHeight: (key: LabelHeightKey, height: CGFloat)?
    var measureTextSize: @MainActor (String, NSFont) -> NSSize = { text, font in
        (text as NSString).size(withAttributes: [.font: font])
    }

    public init(reduceTransparency: ReduceTransparency = .shared) {
        self.reduceTransparency = reduceTransparency
        super.init(frame: .zero)
        wantsLayer = true
        layer?.shadowRadius = 2
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        fill.wantsLayer = true
        fill.layer?.masksToBounds = true
        addSubview(fill)
        label.font = size.font
        label.alignment = .center
        label.lineBreakMode = .byClipping
        // A sibling above the glass, not its content: glass insets that view.
        addSubview(label)
        setAccessibilityElement(false)
        label.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// How big the chip draws; the overlay sets it per hint.
    public var size: Size = .standard {
        didSet {
            guard size != oldValue else { return }
            label.font = size.font
            needsLayout = true
        }
    }

    public var text: String {
        get { label.stringValue }
        set {
            guard newValue != label.stringValue else { return }
            label.stringValue = newValue
            needsLayout = true
        }
    }

    /// The text in the chip's font plus padding, like classic's pill.
    public override var fittingSize: NSSize {
        let currentText = label.stringValue
        let font = size.font
        if let cached = cachedFittingSize, cached.text == currentText, cached.size == size, cached.font == font {
            return cached.result
        }
        let text = measureTextSize(currentText, font)
        let result = NSSize(width: (text.width + size.horizontalPadding * 2).rounded(.up),
                            height: max((text.height + Self.verticalPadding * 2).rounded(.up), size.minimumHeight))
        cachedFittingSize = (currentText, size, font, result)
        return result
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    /// Re-reads the material (Reduce Transparency) and the theme; the
    /// overlay calls it each time the hints show.
    public func refresh() { needsLayout = true }

    /// The material this chip draws now.
    public var material: OverlayMaterial {
        OverlayMaterial.select(liquidGlassAvailable: Glass.isLiquidGlassAvailable,
                               reduceTransparency: reduceTransparency.isEnabled)
    }

    public override func layout() {
        super.layout()
        let radius = bounds.height / 2
        let opaque = material == .opaque
        let heightKey = LabelHeightKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? 2)
        let height: CGFloat
        if let cached = cachedLabelHeight, cached.key == heightKey {
            height = cached.height
        } else {
            height = label.intrinsicContentSize.height
            cachedLabelHeight = (heightKey, height)
        }
        let labelFrame = CGRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: bounds.width, height: height)
        if label.frame != labelFrame { label.frame = labelFrame }
        // Colors of the theme scope the chip sits in (room, workspace or terminal theme).
        performWithTheme {
            let primaryInk = Palette.textPrimary
            if label.textColor != primaryInk { label.textColor = primaryInk }
            if opaque {
                if let glass, !glass.isHidden { glass.isHidden = true }
                if fill.isHidden { fill.isHidden = false }
                if fill.frame != bounds { fill.frame = bounds }
                if let fillLayer = fill.layer {
                    if fillLayer.cornerRadius != radius { fillLayer.cornerRadius = radius }
                    let surfaceCG = Palette.popupSurface.cgColor
                    if fillLayer.backgroundColor != surfaceCG { fillLayer.backgroundColor = surfaceCG }
                    let borderCG = Palette.separator.cgColor
                    if fillLayer.borderColor != borderCG { fillLayer.borderColor = borderCG }
                    let borderW = Metrics.lineWidth(1 / max(window?.backingScaleFactor ?? 2, 1))
                    if fillLayer.borderWidth != borderW { fillLayer.borderWidth = borderW }
                }
                if let layer {
                    if layer.shadowOpacity != 1 { layer.shadowOpacity = 1 }
                    let shadowCG = Palette.shadow.withAlphaComponent(0.22).cgColor
                    if layer.shadowColor != shadowCG { layer.shadowColor = shadowCG }
                    shadowPathCache.update(layer: layer, active: true, rect: bounds, cornerRadius: radius)
                }
            } else {
                // Glass draws its own edge light; a layer shadow under it would darken the see-through center.
                let glass = self.glass ?? makeGlass()
                if glass.isHidden { glass.isHidden = false }
                if glass.frame != bounds { glass.frame = bounds }
                if glass.cornerRadius != radius { glass.cornerRadius = radius }
                // The chip glass level (the theme tint at 1.5 times its alpha): see-through, yet the 10 pt text keeps its contrast over bright content.
                let nextTint = GlassLevel.chip.tint(Palette.glassTint)
                if glass.tintColor != nextTint { glass.tintColor = nextTint }
                if !fill.isHidden { fill.isHidden = true }
                if let layer {
                    if layer.shadowOpacity != 0 { layer.shadowOpacity = 0 }
                    shadowPathCache.update(layer: layer, active: false, cornerRadius: 0)
                }
            }
        }
    }

    private func makeGlass() -> GlassPanelView {
        let glass = GlassPanelView(style: .regular) // glass-level-allow: the chip level's own glass, tinted with GlassLevel.chip below
        glass.translatesAutoresizingMaskIntoConstraints = true
        addSubview(glass, positioned: .below, relativeTo: label)
        self.glass = glass
        return glass
    }
}
