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
    private struct StyleKey: Equatable {
        let text: String
        let scale: CGFloat
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat
    }
    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let outgoing: Bool
        let hasTail: Bool
        let scale: CGFloat
        let backing: CGFloat
    }
    private var lastGradientKey: (topY: CGFloat, height: CGFloat, span: CGFloat, topDown: Bool)?
    private var styledKey: StyleKey?
    private var cachedTextSize: (maxWidth: CGFloat, size: CGSize)?
    private var cachedLayoutKey: LayoutKey?
    private(set) var restyleBuildCount = 0
    private(set) var textMeasureCount = 0
    private(set) var pathBuildCount = 0
    private var attributed = NSAttributedString()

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
        shape.fillColor = fill.cgColor
        textColor = text
        restyle()
    }

    /// The sent bubble's viewport-spanning gradient and its text (caller runs inside `performWithTheme`).
    func applyColors(gradient colors: [NSColor], stops: [NSNumber], text: NSColor) { // theme-scoped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = colors.map(\.cgColor)
        gradient.locations = stops
        CATransaction.commit()
        lastGradientKey = nil
        updateGradientPoints()
        textColor = text
        restyle()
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if styledKey != nil { restyle() }
    }

    private func restyle() {
        var resolved: NSColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = textColor.usingColorSpace(.extendedSRGB)
        }
        let key = resolved.map {
            StyleKey(text: text, scale: scale, r: $0.redComponent, g: $0.greenComponent, b: $0.blueComponent, a: $0.alphaComponent)
        }
        if let key, styledKey == key { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = Self.lineHeight * scale
        paragraph.maximumLineHeight = Self.lineHeight * scale
        let size = HomeBubbleStyle.fontSize * scale
        attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: textColor, .paragraphStyle: paragraph, .kern: Self.kern * scale,
        ])
        styledKey = key
        cachedTextSize = nil
        restyleBuildCount += 1
        ink.attributed = attributed
        needsLayout = true
    }

    private func textSize(maxWidth: CGFloat) -> CGSize {
        let clamped = max(1, maxWidth)
        if let cached = cachedTextSize, cached.maxWidth == clamped { return cached.size }
        textMeasureCount += 1
        let rect = attributed.boundingRect(with: CGSize(width: clamped, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin])
        let measured = CGSize(width: ceil(rect.width), height: ceil(rect.height))
        cachedTextSize = (clamped, measured)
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
        let layoutKey = LayoutKey(bounds: bounds, outgoing: outgoing, hasTail: hasTail, scale: scale, backing: backing)
        if cachedLayoutKey != layoutKey || shape.path == nil {
            cachedLayoutKey = layoutKey
            pathBuildCount += 1
            let path = Self.path(body: bounds, outgoing: outgoing, tail: hasTail, scale: scale)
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
            ink.frame = CGRect(x: Self.padX * scale, y: Self.padY * scale, width: max(0, bounds.width - 2 * Self.padX * scale),
                               height: max(0, bounds.height - 2 * Self.padY * scale))
        }
        updateGradientPoints()
    }

    /// The shared `MessagesLabHome` bubble outline (`BubblePath.make`) in this view's flipped space.
    static func path(body: CGRect, outgoing: Bool, tail: Bool, scale: CGFloat) -> CGPath {
        HomeBubbleStyle.path(body: body, outgoing: outgoing, tail: tail, scale: scale)
    }
}
