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

    struct LabelHeightKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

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
        let opaque: Bool
        let labelHeight: CGFloat
        let textColor: ColorKey
        let fillColor: ColorKey?
        let borderColor: ColorKey?
        let shadowColor: ColorKey?
        let borderWidth: CGFloat
        let glassTint: ColorKey?
    }

    private static let font = CheckedFont.resolve(size: 10) { .monospacedDigitSystemFont(ofSize: 10, weight: .semibold) }
    private static let verticalPadding: CGFloat = 2

    private var glass: GlassPanelView?
    private let fill = NSView()
    private let label = ChromeLabel(labelWithString: "")
    private let reduceTransparency: ReduceTransparency
    private var shadowPathCache = ShadowPathCache()
    private var cachedFittingSize: (text: String, size: Size, font: NSFont, result: NSSize)?
    private(set) var cachedLabelHeight: (key: LabelHeightKey, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    var measureTextSize: @MainActor (String, NSFont) -> NSSize = { text, font in
        (text as NSString).size(withAttributes: [.font: font])
    }
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { $0.intrinsicContentSize.height }
    var onLayoutApply: (@MainActor () -> Void)?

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
            cachedLabelHeight = nil
            needsLayout = true
        }
    }

    public var text: String {
        get { label.stringValue }
        set {
            guard newValue != label.stringValue else { return }
            label.stringValue = newValue
            cachedLabelHeight = nil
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
        let changed = frame.size != newSize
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
        cachedLabelHeight = nil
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

    private func resolvedLabelHeight() -> CGFloat {
        let key = LabelHeightKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedLabelHeight, cached.key == key {
            return cached.height
        }
        let height = measureLabelHeight(label)
        cachedLabelHeight = (key, height)
        return height
    }

    public override func layout() {
        super.layout()
        let radius = bounds.height / 2
        let opaque = material == .opaque
        let height = resolvedLabelHeight()
        // Colors of the theme scope the chip sits in (room, workspace or terminal theme).
        performWithTheme {
            let textColor = Palette.textPrimary
            if opaque {
                let fillColor = Palette.popupSurface
                let borderColor = Palette.separator
                let shadowColor = Palette.shadow.withAlphaComponent(0.22)
                let borderWidth = Metrics.lineWidth(1 / max(window?.backingScaleFactor ?? 2, 1))
                let key: LayoutKey?
                if let textKey = ColorKey(textColor),
                   let fillKey = ColorKey(fillColor),
                   let borderKey = ColorKey(borderColor),
                   let shadowKey = ColorKey(shadowColor) {
                    key = LayoutKey(bounds: bounds, opaque: true, labelHeight: height, textColor: textKey,
                                    fillColor: fillKey, borderColor: borderKey, shadowColor: shadowKey,
                                    borderWidth: borderWidth, glassTint: nil)
                } else {
                    key = nil
                }
                if let key, appliedLayoutKey == key { return }
                let labelFrame = CGRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: bounds.width, height: height)
                if label.frame != labelFrame { label.frame = labelFrame }
                if label.textColor != textColor { label.textColor = textColor }
                if glass?.isHidden == false { glass?.isHidden = true }
                if fill.isHidden { fill.isHidden = false }
                if fill.frame != bounds { fill.frame = bounds }
                if fill.layer?.cornerRadius != radius { fill.layer?.cornerRadius = radius }
                let fillCG = fillColor.cgColor
                if fill.layer?.backgroundColor != fillCG { fill.layer?.backgroundColor = fillCG }
                let borderCG = borderColor.cgColor
                if fill.layer?.borderColor != borderCG { fill.layer?.borderColor = borderCG }
                if fill.layer?.borderWidth != borderWidth { fill.layer?.borderWidth = borderWidth }
                if layer?.shadowOpacity != 1 { layer?.shadowOpacity = 1 }
                let shadowCG = shadowColor.cgColor
                if layer?.shadowColor != shadowCG { layer?.shadowColor = shadowCG }
                if let layer { shadowPathCache.update(layer: layer, active: true, rect: bounds, cornerRadius: radius) }
                appliedLayoutKey = key
                onLayoutApply?()
            } else {
                // The chip glass level (the theme tint at 1.5 times its alpha): see-through, yet the 10 pt text keeps its contrast over bright content.
                let glassTint = GlassLevel.chip.tint(Palette.glassTint)
                let key: LayoutKey?
                if let textKey = ColorKey(textColor), let tintKey = ColorKey(glassTint) {
                    key = LayoutKey(bounds: bounds, opaque: false, labelHeight: height, textColor: textKey,
                                    fillColor: nil, borderColor: nil, shadowColor: nil,
                                    borderWidth: 0, glassTint: tintKey)
                } else {
                    key = nil
                }
                if let key, appliedLayoutKey == key { return }
                let labelFrame = CGRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: bounds.width, height: height)
                if label.frame != labelFrame { label.frame = labelFrame }
                if label.textColor != textColor { label.textColor = textColor }
                // Glass draws its own edge light; a layer shadow under it would darken the see-through center.
                let glass = self.glass ?? makeGlass()
                if glass.isHidden { glass.isHidden = false }
                if glass.frame != bounds { glass.frame = bounds }
                if glass.cornerRadius != radius { glass.cornerRadius = radius }
                if glass.tintColor != glassTint { glass.tintColor = glassTint }
                if !fill.isHidden { fill.isHidden = true }
                if layer?.shadowOpacity != 0 { layer?.shadowOpacity = 0 }
                if let layer { shadowPathCache.update(layer: layer, active: false, cornerRadius: 0) }
                appliedLayoutKey = key
                onLayoutApply?()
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
