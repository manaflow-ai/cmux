import AppKit
import CmuxNextDesign
import QuartzCore

/// The blur under the palette's field, over the rows that scroll up under it (Lucas 2026-12-08: Raycast's, "pixel
/// perfect"). Measured frame by frame on a 2x recording of Raycast's root search: a row under the field is blurred by
/// a Gaussian of sigma 2 pt down to 20 pt from the card's top, 0.5 pt at 50 pt and none from 60 pt, and faded to the
/// card's own colour by ``rowFade`` (the list's mask, not a tint: no colour of its own). Both show only while rows are
/// hidden above; at rest nothing is under the field.
///
/// A backdrop layer with a Gaussian blur under a mask that narrows it (private QuartzCore classes, looked up at run time, as the Messages lab's
/// thread backdrop does): system materials and Liquid Glass lay their own tint over the card and blur far more (clear
/// glass read as sigma 10 pt). Without those classes the rows only fade.
final class PaletteFieldBlurView: NSView {
    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let rendersTopDown: Bool
    }

    /// The list's top mask, points down from the card's top to the rows' alpha there (Raycast, fitted per 4 pt band):
    /// 3 to 13 % under the field, then a straight ramp from 14 % at 48 pt to whole at 97 pt.
    static let rowFade: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0.028), CGPoint(x: 22, y: 0.057), CGPoint(x: 34, y: 0.088),
        CGPoint(x: 42, y: 0.111), CGPoint(x: 46, y: 0.129), CGPoint(x: 50, y: 0.165), CGPoint(x: 54, y: 0.243),
        CGPoint(x: 62, y: 0.38), CGPoint(x: 70, y: 0.525), CGPoint(x: 78, y: 0.668), CGPoint(x: 86, y: 0.831),
        CGPoint(x: 94, y: 0.985), CGPoint(x: 97, y: 1),
    ]
    /// Blur sigma in points down from the card's top (Raycast): whole to 20 pt, a quarter at 50 pt, none at 60 pt.
    static let blurSigma: CGFloat = 2
    static let blurStops: [CGPoint] = [CGPoint(x: 0, y: 1), CGPoint(x: 20, y: 1), CGPoint(x: 50, y: 0.25), CGPoint(x: 60, y: 0)]
    /// How far down the blur reaches, in points.
    static var reach: CGFloat { blurStops.last?.x ?? 0 }
    /// CAFilter's radius per point of sigma (the Messages lab measured radius 10 as sigma 9.5 pt).
    static let radiusPerSigma: CGFloat = 10 / 9.5

    private let backdrop: CALayer? = PaletteFieldBlurView.makeBackdrop()
    /// The blur's strength down the view (``blurStops``), on this view's layer: the blurred backdrop crossfades into
    /// the sharp rows, which reads as a blur that narrows.
    private let mask = CAGradientLayer()
    private var appliedLayoutKey: LayoutKey?
    var onApplyLayout: (@MainActor () -> Void)?
    var onComputeLocations: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
        setAccessibilityElement(false)
        if let backdrop { layer?.addSublayer(backdrop) }
        layer?.masksToBounds = true
        mask.colors = Self.blurStops.map { NSColor.black.withAlphaComponent($0.y).cgColor }
        layer?.mask = mask
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard let layer else { return }
        let rendersTopDown = ScrollEdgeFadeView.rendersTopDown(layer)
        let key = LayoutKey(bounds: layer.bounds, rendersTopDown: rendersTopDown)
        guard appliedLayoutKey != key else { return }
        let heightChanged = appliedLayoutKey?.bounds.height != layer.bounds.height
        Motion.overlays.transaction(nil) {
            if let backdrop, backdrop.frame != layer.bounds { backdrop.frame = layer.bounds }
            if mask.frame != layer.bounds { mask.frame = layer.bounds }
            if heightChanged {
                let denominator = max(layer.bounds.height, 1)
                mask.locations = Self.blurStops.map { NSNumber(value: Double($0.x / denominator)) }
                onComputeLocations?()
            }
            // Gradient location 0 is the field's top on screen.
            let top: CGFloat = rendersTopDown ? 0 : 1
            let start = CGPoint(x: 0.5, y: top)
            let end = CGPoint(x: 0.5, y: 1 - top)
            if mask.startPoint != start { mask.startPoint = start }
            if mask.endPoint != end { mask.endPoint = end }
        }
        appliedLayoutKey = key
        onApplyLayout?()
    }

    /// Shows while rows are under the field, hides at rest, on the same crossfade as the list's top fade.
    func show(_ shown: Bool) {
        let alpha: CGFloat = shown ? 1 : 0
        guard alphaValue != alpha else { return }
        Motion.overlays.animate(.hover, in: self, { self.animator().alphaValue = alpha })
    }

    /// A backdrop layer that blurs what lies under it by ``blurSigma``, or nil without the private classes.
    static func makeBackdrop() -> CALayer? {
        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        // crash-allow: a selector value, not a send; responds(to:) below guards the one perform.
        let make = NSSelectorFromString("filterWithType:")
        guard filterClass.responds(to: make),
              let filter = filterClass.perform(make, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else { return nil }
        // crash-allow: CAFilter stores any key it is given (setValue:forKey: never raises NSUnknownKeyException).
        filter.setValue("gaussianBlur", forKey: "name")
        // crash-allow: CAFilter stores any key it is given (setValue:forKey: never raises NSUnknownKeyException).
        filter.setValue(blurSigma * radiusPerSigma, forKey: "inputRadius")
        // crash-allow: CAFilter stores any key it is given (setValue:forKey: never raises NSUnknownKeyException).
        filter.setValue(true, forKey: "inputNormalizeEdges")
        let layer = backdropClass.init()
        layer.filters = [filter]
        layer.actions = ["bounds": NSNull(), "position": NSNull()]
        // crash-allow: the scale write runs only after responds(to: setScale:) says the setter exists.
        if layer.responds(to: NSSelectorFromString("setScale:")) { layer.setValue(1.0, forKey: "scale") }
        return layer
    }
}
