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
public final class ComposerFieldSurfaceView: UIView {
    /// Lays the surface over `frame` (the field's, in the superview) with `cornerRadius`, its edges on
    /// the pixel grid: each ring is one pixel at 3x, and a field whose edge falls between pixels (Chief's
    /// at 554.71 pt) blurred the outer ring into the next (top rim 40 against 47 on the sides).
    public func follow(_ frame: CGRect, cornerRadius: CGFloat) {
        let aligned = Self.pixelAligned(frame, scale: traitCollection.displayScale)
        if self.frame != aligned { self.frame = aligned }
        self.cornerRadius = cornerRadius
        layoutIfNeeded()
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
            setNeedsLayout()
        }
    }

    /// The rim's inner rings, then the fill; the outermost ring is this view's own background.
    private let inner: [UIView]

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func applyLook() {
        isHidden = look == nil
        guard let look else { return }
        let colors = look.rim.map { UIColor($0) } + [UIColor(look.fill)]
        for (view, color) in zip([self] + inner, colors) { view.backgroundColor = color }
    }
}
#endif
