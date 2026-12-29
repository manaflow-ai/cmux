import AppKit
import CmuxNextDesign
import MessagesLabHome

/// One message in Meet Chief's conversation: Chief's in the Chief chat's received bubble (the Messages tail under
/// the bottom leading corner), or the person's answer in the sent bubble (its viewport-mapped gradient, the tail
/// under the bottom trailing corner), reusing ``HomeBubbleStyle`` from `MessagesLabHome` so the outline, tail,
/// corners, padding and typography match live transcript bubbles pixel for pixel. A bubble with another under it in
/// the same group has no tail, as in Messages. It hugs its text up to the width it is given. Its frame is the body;
/// the tail hangs ``HomeBubbleStyle/tailDrop(outgoing:)`` below its bottom edge inside its horizontal span.
final class HomeChiefOnboardingBubble: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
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

    private struct StyleKey: Equatable {
        let text: String
        let scale: CGFloat
        let font: NSFont
        let color: ColorKey
    }

    private struct PathKey: Equatable {
        let size: CGSize
        let tail: Bool
        let scale: CGFloat
    }

    struct BubbleLayoutKey: Equatable {
        let bounds: CGRect
        let hasTail: Bool
        let scale: CGFloat
        let backing: CGFloat
    }

    /// The text draws in a child view: a layer's own contents sit under its sublayers, so the fill shape would
    /// cover it. A read-only text view, so the message's words can be selected and copied (Lucas 2026-12-08), with no
    /// inset or line padding: it lays the text out as the attributed string's own drawing does.
    private final class Ink: NSTextView {
        var attributed = NSAttributedString() { didSet { textStorage?.setAttributedString(attributed) } }

        init() {
            super.init(frame: .zero)
            isEditable = false
            isSelectable = true
            isRichText = false
            drawsBackground = false
            textContainerInset = .zero
            textContainer?.lineFragmentPadding = 0
            textContainer?.widthTracksTextView = true
            isVerticallyResizable = false
            isHorizontallyResizable = false
        }

        override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }

        required init?(coder: NSCoder) { nil }
    }

    private let shape = CAShapeLayer()
    /// The sent bubble's fill, cut to the bubble's shape.
    private let gradient = CAGradientLayer()
    private let gradientMask = CAShapeLayer()
    private let ink = Ink()
    /// The person's answer (the sent bubble) rather than Chief's.
    let outgoing: Bool
    /// Whether the tail shows (the last bubble of its group).
    var hasTail = true { didSet { if hasTail != oldValue { needsLayout = true } } }
    private var scale: CGFloat = 1
    private var textColor = NSColor.labelColor
    private var lastGradientKey: (topY: CGFloat, height: CGFloat, span: CGFloat, topDown: Bool)?
    private(set) var cachedLayout: (key: BubbleLayoutKey, path: CGPath)?
    private var attributed = NSAttributedString()
    private var renderedStyleKey: StyleKey?
    private var appliedFillKey: ColorKey?
    private var appliedGradientKey: (colors: [ColorKey], stops: [NSNumber])?
    private var cachedSize: (maxWidth: CGFloat, size: CGSize)?
    private var cachedPath: (key: PathKey, path: CGPath)?
    var makeAttributed: @MainActor (String, CGFloat, NSFont, NSColor) -> NSAttributedString = { text, scale, font, color in
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = HomeChiefOnboardingBubble.lineHeight * scale
        paragraph.maximumLineHeight = HomeChiefOnboardingBubble.lineHeight * scale
        let style = (paragraph.copy() as? NSParagraphStyle) ?? paragraph
        return NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: style, .kern: HomeChiefOnboardingBubble.kern * scale,
        ])
    }
    var measureTextSize: @MainActor (NSAttributedString, CGFloat) -> CGSize = { attributed, width in
        let rect = attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin])
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }
    var buildPath: @MainActor (CGRect, Bool, Bool, CGFloat) -> CGPath = HomeChiefOnboardingBubble.path

    static var padX: CGFloat { HomeBubbleStyle.padX }
    static var padY: CGFloat { HomeBubbleStyle.padY }
    static var radius: CGFloat { HomeBubbleStyle.radius }
    static var lineHeight: CGFloat { HomeBubbleStyle.lineHeight }
    static var kern: CGFloat { HomeBubbleStyle.bodyKern }

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            setAccessibilityLabel(text)
            restyle()
        }
    }

    init(outgoing: Bool = false) {
        self.outgoing = outgoing
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(shape)
        gradient.mask = gradientMask
        gradient.isHidden = !outgoing
        shape.isHidden = outgoing
        layer?.addSublayer(gradient)
        ink.setAccessibilityElement(false)
        addSubview(ink)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        restyle()
    }

    /// The Chief chat's received bubble and its text (caller runs inside `performWithTheme`).
    func applyColors(fill: NSColor, text: NSColor) { // theme-scoped
        let fillKey = ColorKey(fill, in: effectiveAppearance)
        if fillKey == nil || appliedFillKey != fillKey {
            shape.fillColor = fill.cgColor
            appliedFillKey = fillKey
        }
        textColor = text
        restyle()
    }

    /// The sent bubble's viewport-spanning gradient and its text (caller runs inside `performWithTheme`).
    func applyColors(gradient colors: [NSColor], stops: [NSNumber], text: NSColor) { // theme-scoped
        let colorKeys = colors.compactMap { ColorKey($0, in: effectiveAppearance) }
        let matched = colorKeys.count == colors.count
            && appliedGradientKey?.colors == colorKeys
            && appliedGradientKey?.stops == stops
        if !matched {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.colors = colors.map(\.cgColor)
            gradient.locations = stops
            CATransaction.commit()
            appliedGradientKey = colorKeys.count == colors.count ? (colorKeys, stops) : nil
            lastGradientKey = nil
        }
        updateGradientPoints()
        textColor = text
        restyle()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    /// Maps the full viewport-spanning outgoing gradient onto this bubble's vertical band in the transcript pane,
    /// preserving intermediate stops and flat ends outside the viewport (matching `MessagesLabHome`'s `RowCell.placeFill`).
    func updateGradientPoints() {
        guard outgoing, !isHidden else { return }
        let h = gradient.bounds.height
        guard h > 0 else { return }
        let span = max(1, HomeBubbleStyle.gradientHeight * scale)
        let topY = superview.map { $0.frame.minY + frame.minY } ?? frame.minY
        let topDown = ScrollEdgeFadeView.rendersTopDown(gradient)
        if let last = lastGradientKey, last.topY == topY, last.height == h, last.span == span, last.topDown == topDown {
            return
        }
        lastGradientKey = (topY, h, span, topDown)
        let y0 = -topY / h
        let y1 = (span - topY) / h
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.startPoint = CGPoint(x: 0.5, y: topDown ? y0 : 1 - y0)
        gradient.endPoint = CGPoint(x: 0.5, y: topDown ? y1 : 1 - y1)
        CATransaction.commit()
    }

    private func restyle() {
        let font = NSFont.systemFont(ofSize: HomeBubbleStyle.fontSize * scale)
        let key = ColorKey(textColor, in: effectiveAppearance).map {
            StyleKey(text: text, scale: scale, font: font, color: $0)
        }
        if let key, renderedStyleKey == key, attributed.string == text { return }
        attributed = makeAttributed(text, scale, font, textColor)
        renderedStyleKey = key
        cachedSize = nil
        ink.attributed = attributed
        needsLayout = true
    }

    private func textSize(maxWidth: CGFloat) -> CGSize {
        let width = max(1, maxWidth)
        if let cachedSize, cachedSize.maxWidth == width { return cachedSize.size }
        let measured = measureTextSize(attributed, width)
        cachedSize = (width, measured)
        return measured
    }

    /// The body's size when it may be up to `width` wide: its text's widest line plus the padding.
    func size(maxWidth width: CGFloat) -> CGSize {
        let text = textSize(maxWidth: width - 2 * Self.padX * scale)
        return CGSize(width: text.width + 2 * Self.padX * scale, height: text.height + 2 * Self.padY * scale)
    }

    override func layout() {
        super.layout()
        let backing = window?.backingScaleFactor ?? 2
        let layoutKey = BubbleLayoutKey(bounds: bounds, hasTail: hasTail, scale: scale, backing: backing)
        if cachedLayout?.key != layoutKey {
            let pathKey = PathKey(size: bounds.size, tail: hasTail, scale: scale)
            let path: CGPath
            if let cachedPath, cachedPath.key == pathKey {
                path = cachedPath.path
            } else {
                path = buildPath(bounds, outgoing, hasTail, scale)
                cachedPath = (pathKey, path)
            }
            cachedLayout = (layoutKey, path)
            let drop = hasTail ? ceil(HomeBubbleStyle.tailDrop(outgoing: outgoing) * scale) : 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shape.contentsScale = backing
            shape.frame = bounds
            shape.path = path
            // The gradient layer extends below the body so the hanging tail is never clipped.
            gradient.contentsScale = backing
            gradient.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + drop)
            gradientMask.contentsScale = backing
            gradientMask.frame = gradient.bounds
            gradientMask.path = path
            CATransaction.commit()
            let inkRect = CGRect(x: Self.padX * scale, y: Self.padY * scale, width: max(0, bounds.width - 2 * Self.padX * scale),
                                 height: max(0, bounds.height - 2 * Self.padY * scale))
            if ink.frame != inkRect { ink.frame = inkRect }
        }
        updateGradientPoints()
    }

    /// The shared `MessagesLabHome` bubble outline (`BubblePath.make`) in this view's flipped space.
    static func path(body: CGRect, outgoing: Bool, tail: Bool, scale: CGFloat) -> CGPath {
        HomeBubbleStyle.path(body: body, outgoing: outgoing, tail: tail, scale: scale)
    }
}
