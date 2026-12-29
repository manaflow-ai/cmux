import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// A group header's disclosure chevron that turns between closed (pointing right) and open (pointing down)
/// (Lawrence msg 15763: "should animate rotation of the chevron when i open/close group").
///
/// One right-pointing glyph turns a quarter turn on the sidebar's motion gate, so a user's fold turns it as the
/// rows slide (`MotionSpring.appear` opening, `.disappear` closing, the springs the rows use). Reduce Motion,
/// animations off and a change nobody here asked for set the new angle at once. The glyph is a layer the view
/// owns, filled with ``contentTintColor`` through the image's alpha, so the turn is about its center: AppKit owns a
/// view's own layer geometry (anchor at the origin) and would turn it about a corner.
final class DisclosureChevronView: NSView {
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

    private struct PaintKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let glyphSide: CGFloat
    }

    /// The glyph: a fill in ``contentTintColor`` masked by the chevron image, turned about its center.
    private let glyph = CALayer()
    private let shape = CALayer()
    /// The glyph's side, in points.
    var glyphSide: CGFloat = Metrics.smallIconSize { didSet { if glyphSide != oldValue { needsLayout = true } } }
    /// The chevron's ink.
    var contentTintColor: NSColor? { didSet { paint() } }
    /// The glyph shown, and the window scale it was drawn for (nil before a window).
    private var image: NSImage?
    private var shownScale: CGFloat?
    /// Whether the chevron points down (the group is open).
    private(set) var isOpen = false
    private var appliedTurnAngle: CGFloat?
    private var appliedPaintKey: PaintKey?
    private var appliedLayoutKey: LayoutKey?
    var onSetTurn: (@MainActor () -> Void)?
    var onPaint: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    /// The glyph's turn, in radians, for `open`: a quarter turn clockwise on screen, from right to down. The glyph is
    /// a sublayer of this view's layer, and AppKit draws a view's sublayers in the view's own coordinates wherever
    /// the view is shown, so the sign follows this view's ``isFlipped``: y runs up here, where a positive angle turns
    /// counterclockwise, so down is negative. Never a reading of the layers above the glyph
    /// (`contentsAreFlipped`): AppKit links a view's layer into its window's tree only when the window next draws,
    /// so a header configured before that (a group's lifted card) read a tree that was not the one it is drawn in,
    /// took the other sign and pointed up (user, 2026-12-08: the arrow only ever faces right or down).
    private func angle(open: Bool) -> CGFloat {
        guard open else { return 0 }
        return isFlipped ? .pi / 2 : -.pi / 2
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(glyph)
        glyph.mask = shape
        shape.contentsGravity = .resizeAspect
        let still: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(),
                                             "contents": NSNull(), "transform": NSNull()]
        glyph.actions = still
        shape.actions = still
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func isAccessibilityElement() -> Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Points the chevron down (`open`) or right. `animated` turns it on the sidebar's motion gate, which sets the
    /// angle at once under Reduce Motion or with animations off; otherwise it takes the angle at once.
    ///
    /// The turn reaches the screen with the rest of its main-thread turn (the rows a fold shows), never ahead of it:
    /// the angle is written with no transaction of its own (the glyph's `actions` keep that write from animating),
    /// so it joins the turn's transaction, or opens it. Written inside its own `CATransaction` pair, it was sent to
    /// the render server at once whenever nothing else had written a layer yet in that turn (a fold from the
    /// keyboard, a script or another window, in a list no taller than its viewport), and the arrow then showed open
    /// one frame before its rows. The spring's own pair (`MotionGate.set`) nests in the turn's the same way.
    func setOpen(_ open: Bool, animated: Bool) {
        let changed = open != isOpen
        isOpen = open
        let target = angle(open: open)
        guard animated else {
            let hadAnimation = glyph.animation(forKey: Self.rotation) != nil
            if hadAnimation { glyph.removeAnimation(forKey: Self.rotation) }
            if hadAnimation || appliedTurnAngle != target { setTurn(target) }
            return
        }
        guard changed else {
            if glyph.animation(forKey: Self.rotation) == nil, appliedTurnAngle != target { setTurn(target) }
            return
        }
        // Where the arrow shows now, read before the write below moves the model: the spring starts there.
        let shown = Motion.sidebar.presentationValue(glyph, Self.rotation)
        setTurn(target)
        Motion.sidebar.set(glyph, Self.rotation, to: target, spring: open ? .appear : .disappear, from: shown)
    }

    static let rotation = "transform.rotation.z"

    /// Sets the glyph's model turn to `angle` about its center: the turn is the glyph's only transform, so this is
    /// the value `transform.rotation.z` animates, set as a typed transform rather than by key-value coding.
    private func setTurn(_ angle: CGFloat) {
        glyph.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        appliedTurnAngle = angle
        onSetTurn?()
    }

    /// The chevron image (a template glyph pointing right). The view always shows the one chevron glyph, so an image
    /// of the size it already shows, at the same window scale, is not drawn again.
    func setImage(_ image: NSImage?) {
        guard image?.size != self.image?.size || (image == nil) != (self.image == nil)
                || window?.backingScaleFactor != shownScale else { return }
        self.image = image
        if let image { glyphSide = max(image.size.width, image.size.height) }
        let scale = window?.backingScaleFactor ?? WindowlessScale.current ?? 2
        Motion.sidebar.transaction(nil) {
            shownScale = window?.backingScaleFactor
            shape.contents = image?.layerContents(forContentsScale: scale)
            shape.contentsScale = scale
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        glyph.contentsScale = scale
        shape.contentsScale = scale
        let shown = image
        image = nil
        setImage(shown)
        paint()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        paint()
    }

    override func layout() {
        super.layout()
        let key = LayoutKey(bounds: bounds, glyphSide: glyphSide)
        if appliedLayoutKey == key { return }
        Motion.sidebar.transaction(nil) {
            let side = min(glyphSide, bounds.width, bounds.height)
            let glyphBounds = CGRect(x: 0, y: 0, width: side, height: side)
            if glyph.bounds != glyphBounds { glyph.bounds = glyphBounds }
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            if glyph.position != center { glyph.position = center }
            if shape.frame != glyphBounds { shape.frame = glyphBounds }
        }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let resolved = contentTintColor ?? .secondaryLabelColor
            let key = ColorKey(resolved).map { PaintKey(color: $0, scale: scale) }
            if let key, appliedPaintKey == key { return }
            let color = resolved.cgColor
            Motion.sidebar.transaction(nil) { glyph.backgroundColor = color }
            appliedPaintKey = key
            onPaint?()
        }
    }
}
