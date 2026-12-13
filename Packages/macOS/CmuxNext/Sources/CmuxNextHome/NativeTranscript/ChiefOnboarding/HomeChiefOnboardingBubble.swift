import AppKit
import CmuxNextDesign

/// One message in Meet Chief's conversation: Chief's in the Chief chat's received bubble (the Messages tail at the
/// bottom leading corner), or the person's answer in the sent bubble (its top to bottom gradient, the tail at the
/// bottom trailing corner), with the transcript's measured metrics (CmuxHomeRender `Style`: 13 pt text on 16 pt
/// lines, 0.28 % tighter, 7 by 12 points of padding, a 15 point radius). A bubble with another under it in the same
/// group has no tail, as in Messages. It hugs its text up to the width it is given. Its frame is the body; the tail
/// reaches ``tailReach`` past its edge.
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
    private var attributed = NSAttributedString()

    static let padX: CGFloat = 12
    static let padY: CGFloat = 7
    static let radius: CGFloat = 15
    static let lineHeight: CGFloat = 16
    static let kern: CGFloat = -0.0028
    /// How far the tail curls out past the body's leading edge.
    static let tailReach: CGFloat = 5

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

    /// The sent bubble's gradient, top to bottom, and its text (caller runs inside `performWithTheme`).
    func applyColors(gradient colors: [NSColor], stops: [NSNumber], text: NSColor) { // theme-scoped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = colors.map(\.cgColor)
        gradient.locations = stops
        CATransaction.commit()
        textColor = text
        restyle()
    }

    private func restyle() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = Self.lineHeight * scale
        paragraph.maximumLineHeight = Self.lineHeight * scale
        let size = TypeScale.Base.body * scale
        attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: textColor, .paragraphStyle: paragraph, .kern: Self.kern * size,
        ])
        ink.attributed = attributed
        needsLayout = true
    }

    private func textSize(maxWidth: CGFloat) -> CGSize {
        let rect = attributed.boundingRect(with: CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin])
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }

    /// The body's size when it may be up to `width` wide: its text's widest line plus the padding.
    func size(maxWidth width: CGFloat) -> CGSize {
        let text = textSize(maxWidth: width - 2 * Self.padX * scale)
        return CGSize(width: text.width + 2 * Self.padX * scale, height: text.height + 2 * Self.padY * scale)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = Self.path(body: bounds, radius: min(Self.radius * scale, bounds.height / 2), scale: scale,
                             tail: hasTail ? (outgoing ? .trailing : .leading) : nil)
        shape.frame = bounds
        shape.path = path
        // The gradient spans the body and the tail (the tail takes the bottom colour, as the lab's `--imsg-out-bot`).
        let reach = Self.tailReach * scale
        gradient.frame = bounds.insetBy(dx: -reach, dy: 0)
        gradientMask.frame = gradient.bounds
        // Gradient location 0 is the bubble's top on screen.
        let top: CGFloat = ScrollEdgeFadeView.rendersTopDown(gradient) ? 0 : 1
        gradient.startPoint = CGPoint(x: 0.5, y: top)
        gradient.endPoint = CGPoint(x: 0.5, y: 1 - top)
        gradientMask.path = Self.path(body: bounds.offsetBy(dx: reach, dy: 0), radius: min(Self.radius * scale, bounds.height / 2),
                                      scale: scale, tail: hasTail ? .trailing : nil)
        CATransaction.commit()
        ink.frame = CGRect(x: Self.padX * scale, y: Self.padY * scale, width: max(0, bounds.width - 2 * Self.padX * scale),
                           height: max(0, bounds.height - 2 * Self.padY * scale))
    }

    enum Tail { case leading, trailing }

    /// The body with its tail (the lab's Messages wing, 14 by 16 points, 5 points out past the leading edge for
    /// Chief's, the trailing edge for the person's, flush with the bottom), in this view's flipped space; nil: no
    /// tail.
    static func path(body: CGRect, radius: CGFloat, scale: CGFloat, tail side: Tail? = .leading) -> CGPath {
        let rounded = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
        guard let side else { return rounded }
        let tail = CGMutablePath()
        let leading = side == .leading
        let originX = leading ? body.minX - tailReach * scale : body.maxX + tailReach * scale
        let origin = CGPoint(x: originX, y: body.maxY - 16 * scale)
        // The lab's TAIL_IN, mirrored for TAIL_OUT.
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + (leading ? x : -x) * scale, y: origin.y + y * scale)
        }
        tail.move(to: p(14, 0))
        tail.addLine(to: p(5, 0))
        tail.addLine(to: p(5, 7))
        tail.addCurve(to: p(0, 15.6), control1: p(5, 11.4), control2: p(2.8, 14.3))
        tail.addCurve(to: p(11.2, 12.6), control1: p(3.9, 16.2), control2: p(8.4, 15.1))
        tail.addCurve(to: p(14, 6.5), control1: p(12.8, 11.1), control2: p(14, 9))
        tail.closeSubpath()
        return rounded.union(tail)
    }
}
