public import AppKit
import CmuxNextDesign

/// The corner pill naming the agent on a tab (`TabPresence`). Passive: it takes no clicks and is not
/// an accessibility element (the tab itself carries the presence for VoiceOver).
@MainActor
public final class AgentPresenceTagView: NSView {
    private static let glyphSide: CGFloat = 11

    struct LabelSizeKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let hasDrive: Bool
        let space1: CGFloat
        let space2: CGFloat
        let labelHeight: CGFloat
    }

    struct LayerKey: Equatable {
        let backgroundColor: CGColor
        let inkColor: CGColor
        let driveSymbol: String?
        let scale: CGFloat
    }

    let label = ChromeLabel(labelWithString: "")
    private let glyph = CALayer()
    public private(set) var presence: TabPresence?
    private(set) var cachedLabelSize: (key: LabelSizeKey, size: NSSize)?
    private var appliedInkColor: CGColor?
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedLayerKey: LayerKey?

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.controlCornerRadius
        layer?.cornerCurve = .continuous
        label.font = Typography.caption
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        glyph.contentsGravity = .resizeAspect
        glyph.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(glyph)
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override public var wantsUpdateLayer: Bool { true }
    override public var isFlipped: Bool { true }
    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    public func configure(_ presence: TabPresence?) {
        guard presence != self.presence else { return }
        self.presence = presence
        let hidden = presence == nil
        if isHidden != hidden { isHidden = hidden }
        let nextText = presence?.summary ?? ""
        if label.stringValue != nextText { label.stringValue = nextText }
        let font = Typography.caption
        if label.font != font { label.font = font }
        appliedLayoutKey = nil
        appliedLayerKey = nil
        applyInk()
        needsDisplay = true
        needsLayout = true
    }

    /// Places the tag at `content`'s top-right with its top at `top` (both in the superview's
    /// coordinates), left of the `trailing` width another corner control takes (the zoom indicator).
    public func place(in content: NSRect, top: CGFloat, trailing: CGFloat = 0) {
        let inset = Metrics.space2
        let size = fittingSize(maxWidth: max(0, content.width / 2 - inset - trailing))
        let next = NSRect(x: content.maxX - inset - trailing - size.width, y: top + inset, width: size.width, height: size.height)
        if frame != next { frame = next }
    }

    /// The tag's size for its text, at most `maxWidth` wide.
    public func fittingSize(maxWidth: CGFloat) -> NSSize {
        let text = labelSize
        let pad = Metrics.space2
        return NSSize(width: min(maxWidth, text.width + 2 * pad + glyphWidth), height: text.height + Metrics.space1)
    }

    /// The label frame that draws the whole text. Not `intrinsicContentSize`:
    /// that is the alignment rect, 4 pt narrower than the cell draws in, and
    /// the cell cut 3-4 characters at that width. The cell needs its
    /// `cellSize` plus about a point (measured on macOS 26).
    private var labelSize: NSSize {
        let key = LabelSizeKey(text: label.stringValue, font: label.font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedLabelSize, cached.key == key { return cached.size }
        let cell = label.naturalSize
        let size = NSSize(width: ceil(cell.width) + 1, height: ceil(label.intrinsicContentSize.height))
        cachedLabelSize = (key, size)
        return size
    }

    /// The glyph and its gap, 0 without a drive.
    private var glyphWidth: CGFloat { presence?.drive == nil ? 0 : Self.glyphSide + Metrics.space1 }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        appliedLayoutKey = nil
        appliedLayerKey = nil
        needsLayout = true
        needsDisplay = true
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyInk()
        if window != nil { needsDisplay = true }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyInk()
        needsDisplay = true
    }

    private func applyInk() {
        guard let presence else { return }
        performWithTheme {
            let ink = AgentPresenceColor(key: presence.colorKey).ink
            let inkCG = ink.cgColor
            guard appliedInkColor != inkCG else { return }
            appliedInkColor = inkCG
            label.textColor = ink
        }
    }

    override public func layout() {
        super.layout()
        let h = labelSize.height, g = Self.glyphSide
        let space1 = Metrics.space1, space2 = Metrics.space2
        let hasDrive = presence?.drive != nil
        let key = LayoutKey(bounds: bounds, hasDrive: hasDrive, space1: space1, space2: space2, labelHeight: h)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let glyphFrame = hasDrive ? CGRect(x: space2, y: (bounds.height - g) / 2, width: g, height: g) : .zero
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        let x = space2 + (hasDrive ? g + space1 : 0)
        let labelFrame = NSRect(x: x, y: (bounds.height - h) / 2, width: max(0, bounds.width - x - space2), height: h)
        if label.frame != labelFrame { label.frame = labelFrame }
    }

    override public func updateLayer() {
        guard let presence else { return }
        performWithTheme {
            let agent = AgentPresenceColor(key: presence.colorKey)
            let bgCG = agent.color.cgColor
            let inkCG = agent.ink.cgColor
            let scale = window?.backingScaleFactor ?? 2
            let driveSymbol = presence.drive?.symbol
            let key = LayerKey(backgroundColor: bgCG, inkColor: inkCG, driveSymbol: driveSymbol, scale: scale)
            if appliedLayerKey == key, layer?.backgroundColor == bgCG { return }
            appliedLayerKey = key
            if layer?.backgroundColor != bgCG { layer?.backgroundColor = bgCG }
            if glyph.contentsScale != scale { glyph.contentsScale = scale }
            glyph.contents = driveSymbol.flatMap { symbol in
                TabSymbolCache.shared.layerContents(
                    named: symbol,
                    tint: agent.ink,
                    pointSize: Self.glyphSide,
                    weight: .semibold,
                    scale: scale
                )
            }
        }
    }
}
