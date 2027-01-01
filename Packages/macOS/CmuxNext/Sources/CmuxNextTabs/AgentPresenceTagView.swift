public import AppKit
import CmuxNextDesign

/// A pane's agent name tag (cx-gg84): who is acting in the pane's selected
/// tab and what it touches (`Claude Code · Editing app.rs:42`), in a
/// small-radius rect of the agent's presence color at the content's top-right.
/// An agent driving the screen or a browser (`TabPresence.drive`) leads with that
/// glyph, the same mark as its tab chip and sidebar row. It passes clicks through
/// to the content under it.
public final class AgentPresenceTagView: NSView {
    struct LabelSizeKey: Equatable {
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

    private struct RenderKey: Equatable {
        let background: ColorKey
        let ink: ColorKey
        let driveSymbol: String?
        let scale: CGFloat
    }

    let label = ChromeLabel(labelWithString: "")
    /// What the agent drives, before the text; hidden for quieter activity.
    private let glyph = CALayer()
    private static let glyphSide: CGFloat = 11
    private(set) var cachedLabelSize: (key: LabelSizeKey, size: NSSize)?
    public private(set) var presence: TabPresence?
    private var appliedRenderKey: RenderKey?
    var measureLabelSize: @MainActor (ChromeLabel) -> NSSize = {
        NSSize(width: ceil($0.naturalSize.width) + 1, height: ceil($0.intrinsicContentSize.height))
    }
    var onUpdateLayer: (@MainActor () -> Void)?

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
        let captionFont = Typography.caption
        guard presence != self.presence || label.font != captionFont else { return }
        self.presence = presence
        let nextHidden = presence == nil
        if isHidden != nextHidden { isHidden = nextHidden }
        let nextText = presence?.summary ?? ""
        if label.stringValue != nextText {
            label.stringValue = nextText
            cachedLabelSize = nil
        }
        if label.font != captionFont {
            label.font = captionFont
            cachedLabelSize = nil
        }
        if presence == nil { appliedRenderKey = nil }
        needsDisplay = true
        needsLayout = true
    }

    /// Places the tag at `content`'s top-right with its top at `top` (both in the superview's
    /// coordinates), left of the `trailing` width another corner control takes (the zoom indicator).
    public func place(in content: NSRect, top: CGFloat, trailing: CGFloat = 0) {
        let inset = Metrics.space2
        let size = fittingSize(maxWidth: max(0, content.width / 2 - inset - trailing))
        let nextFrame = NSRect(x: content.maxX - inset - trailing - size.width, y: top + inset, width: size.width, height: size.height)
        if frame != nextFrame { frame = nextFrame }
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
        let size = measureLabelSize(label)
        cachedLabelSize = (key, size)
        return size
    }

    /// The glyph and its gap, 0 without a drive.
    private var glyphWidth: CGFloat { presence?.drive == nil ? 0 : Self.glyphSide + Metrics.space1 }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedLabelSize = nil
        needsLayout = true
    }

    override public func layout() {
        super.layout()
        let h = labelSize.height, g = Self.glyphSide
        let nextGlyphFrame = presence?.drive == nil ? .zero : CGRect(x: Metrics.space2, y: (bounds.height - g) / 2, width: g, height: g)
        if glyph.frame != nextGlyphFrame { glyph.frame = nextGlyphFrame }
        let x = Metrics.space2 + glyphWidth
        let nextLabelFrame = NSRect(x: x, y: (bounds.height - h) / 2, width: max(0, bounds.width - x - Metrics.space2), height: h)
        if label.frame != nextLabelFrame { label.frame = nextLabelFrame }
    }

    override public func updateLayer() {
        guard let presence else { return }
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let agent = AgentPresenceColor(key: presence.colorKey)
            let background = agent.color
            let ink = agent.ink
            let key: RenderKey?
            if let bgKey = ColorKey(background), let inkKey = ColorKey(ink) {
                key = RenderKey(background: bgKey, ink: inkKey, driveSymbol: presence.drive?.symbol, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedRenderKey == key { return }
            layer?.backgroundColor = background.cgColor
            label.textColor = ink
            if glyph.contentsScale != scale { glyph.contentsScale = scale }
            glyph.contents = presence.drive.flatMap { drive in
                TabSymbolCache.shared.layerContents(
                    named: drive.symbol,
                    tint: ink,
                    pointSize: Self.glyphSide,
                    weight: .semibold,
                    scale: scale
                )
            }
            appliedRenderKey = key
            onUpdateLayer?()
        }
    }
}
