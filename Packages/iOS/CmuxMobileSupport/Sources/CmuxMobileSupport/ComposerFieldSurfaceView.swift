#if os(iOS)
import SwiftUI
public import UIKit

/// A UIKit composer field's drawn surface: the one-line Liquid Glass field's fill and its three
/// rim rings (``ComposerFieldLook``) in the field's rounded shape, at any height. Chief's and New
/// Message's field (`ConversationComposerView`) lays it behind its glass view, over the same frame,
/// and turns the glass off while it shows; the terminal's SwiftUI field draws the same look
/// (`ComposerFieldSurface`).
///
/// Nested views, outermost ring first, each a ring's width inside the one around it with its corner
/// radius less that inset (as SwiftUI's inset rounded rectangle). The host places it with
/// ``follow(_:cornerRadius:)`` in its own layout pass, so a change made inside an animation (the
/// keyboard's, the audio stage's spring) moves every ring with it.
///
/// A finger on the field (``touch(at:)``, from the field's ``ComposerFieldPress/touchWatcher(onChange:)``)
/// lights it as the interactive glass does, with the terminal's drawn field's own light
/// (``ComposerTouchLight``, hosted in the fill, inside the rim) and its 1.6 pt grow, which Reduce Motion
/// leaves out.
public final class ComposerFieldSurfaceView: UIView {
    /// Lays the surface over `frame` (the field's, in the superview) with `cornerRadius`, its edges on
    /// the pixel grid: each ring is one pixel at 3x, and a field whose edge falls between pixels (Chief's
    /// at 554.71 pt) blurred the outer ring into the next (top rim 40 against 47 on the sides). Under a
    /// finger it lies ``ComposerFieldLook/touchGrow`` out on every side.
    public func follow(_ frame: CGRect, cornerRadius: CGFloat) {
        field = frame
        self.cornerRadius = cornerRadius
        place()
        layoutIfNeeded()
    }

    /// The field's frame the surface follows (``follow(_:cornerRadius:)``).
    private var field: CGRect = .zero

    /// The finger on the field, in the field's own space; the touch light follows it.
    public let press = ComposerFieldPress()

    /// The surface stands out by ``ComposerFieldLook/touchGrow`` while a finger is on it.
    public private(set) var isGrown = false

    /// A finger at `point` on the field, in its own space, or nil when it lifted: the light flares and
    /// follows it, and the surface grows; both settle back as it lifts.
    public func touch(at point: CGPoint?) {
        press.update(point)
        updateGrow()
    }

    /// Grown while a finger is down on a drawn look, without Reduce Motion: the interactive glass's
    /// spring out and back (`ComposerFieldSurface`'s `TouchGrow` on the terminal's field).
    private func updateGrow() {
        let grow = ComposerFieldLook.grows(isDown: press.isDown, drawn: look != nil,
                                           reduceMotion: UIAccessibility.isReduceMotionEnabled)
        guard grow != isGrown else { return }
        isGrown = grow
        // The light clips itself to the fill's shape at its final frame at once, while the fill springs
        // there: the fill clips it while the surface moves, and at rest clips nothing (no offscreen pass).
        if grow { inner.last?.clipsToBounds = true }
        UIView.animate(springDuration: ComposerFieldLook.touchFade, bounce: ComposerFieldLook.touchGrowBounce,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.place()
            self.layoutIfNeeded()
        } completion: { _ in
            if !self.isGrown { self.inner.last?.clipsToBounds = false }
        }
    }

    /// The frame for the field, grown under a finger, on the pixel grid.
    private func place() {
        let grow = isGrown ? ComposerFieldLook.touchGrow : 0
        let aligned = Self.pixelAligned(field.insetBy(dx: -grow, dy: -grow), scale: traitCollection.displayScale)
        if frame != aligned { frame = aligned }
    }

    /// `rect` with each edge on the nearest pixel at `scale`.
    public static func pixelAligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
        guard scale > 0, !rect.isNull, !rect.isInfinite else { return rect }
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = snap(rect.minX), minY = snap(rect.minY)
        return CGRect(x: minX, y: minY, width: snap(rect.maxX) - minX, height: snap(rect.maxY) - minY)
    }

    /// The look drawn, or nil: nothing is drawn (the field keeps the system's glass).
    public var look: ComposerFieldLook? {
        didSet {
            guard look != oldValue else { return }
            applyLook()
        }
    }

    /// The field's corner radius (continuous corners, as the glass's).
    public var cornerRadius: CGFloat = 0 {
        didSet {
            guard cornerRadius != oldValue else { return }
            light?.rootView = SurfaceTouchLight(press: press, cornerRadius: cornerRadius)
            setNeedsLayout()
        }
    }

    /// The rim's inner rings, then the fill; the outermost ring is this view's own background.
    private let inner: [UIView]
    /// The touch light, in the fill (which clips it while the surface grows or settles back) and laid out
    /// over the whole surface, so a press point in the field's space is one in its own: made with the
    /// first look, so it is there before the first touch lands.
    private var light: UIHostingController<SurfaceTouchLight>?

    public override init(frame: CGRect) {
        inner = (1...3).map { _ in UIView() }
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        layer.cornerCurve = .continuous
        var parent: UIView = self
        for view in inner {
            view.isUserInteractionEnabled = false
            view.layer.cornerCurve = .continuous
            parent.addSubview(view)
            parent = view
        }
        applyLook()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = cornerRadius
        // Each inner view one ring's width inside its parent: the two inner rings, then the fill at
        // the rim's inner edge (three rings make the rim's width).
        var size = bounds.size
        var inset: CGFloat = 0
        for view in inner {
            size = CGSize(width: max(0, size.width - 2 * ComposerFieldLook.ringWidth),
                          height: max(0, size.height - 2 * ComposerFieldLook.ringWidth))
            inset += ComposerFieldLook.ringWidth
            view.frame = CGRect(origin: CGPoint(x: ComposerFieldLook.ringWidth, y: ComposerFieldLook.ringWidth), size: size)
            view.layer.cornerRadius = max(0, cornerRadius - inset)
        }
        if let light, let fill = inner.last { light.view.frame = convert(bounds, to: fill) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func applyLook() {
        isHidden = look == nil
        updateGrow()
        guard let look else { return }
        let colors = look.rim.map { UIColor($0) } + [UIColor(look.fill)]
        for (view, color) in zip([self] + inner, colors) { view.backgroundColor = color }
        if light == nil, let fill = inner.last {
            let host = UIHostingController(rootView: SurfaceTouchLight(press: press, cornerRadius: cornerRadius))
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            fill.addSubview(host.view)
            light = host
            setNeedsLayout()
        }
    }
}

/// ``ComposerTouchLight`` in the surface's own space: the press points are the field's, laid out left
/// to right as UIKit's frames are, also in a right-to-left language.
struct SurfaceTouchLight: View {
    let press: ComposerFieldPress
    let cornerRadius: CGFloat

    var body: some View {
        ComposerTouchLight(press: press, cornerRadius: cornerRadius)
            .environment(\.layoutDirection, .leftToRight)
    }
}
#endif
