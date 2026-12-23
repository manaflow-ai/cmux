#if os(macOS)
import AppKit
import QuartzCore

/// Where what lies under the transcript shows through it (a web page's menus, its find bar, its picture viewer, when the
/// transcript is drawn over the page): nothing is drawn there, and the pointer goes to what shows.
extension MetalTranscriptNSView {
    /// One such part, in the view's coordinates, its corners round.
    public struct Opening: Equatable, Sendable {
        public var rect: CGRect
        public var radius: CGFloat

        public init(rect: CGRect, radius: CGFloat = 0) { self.rect = rect; self.radius = radius }

        /// Its shape, in a space `height` tall whose y runs up (`upright`) or down as the view's.
        func path(upright height: CGFloat? = nil) -> CGPath {
            let round = max(0, min(radius, rect.width / 2, rect.height / 2))
            let place = height.map { CGRect(x: rect.minX, y: $0 - rect.maxY, width: rect.width, height: rect.height) } ?? rect
            return CGPath(roundedRect: place, cornerWidth: round, cornerHeight: round, transform: nil)
        }
    }

    /// Leaves ``openings`` out of what the view draws, at its size now.
    func cutOpenings() {
        guard let layer else { return }
        let cut = openings.filter { $0.rect.intersects(bounds) }
        guard !cut.isEmpty else {
            if layer.mask != nil { layer.mask = nil }
            return
        }
        let mask = layer.mask as? CAShapeLayer ?? CAShapeLayer()
        // It follows a popup at once: no implicit fade.
        mask.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        mask.frame = bounds
        mask.fillRule = .evenOdd
        // One can lie over another (a menu and its submenu).
        mask.path = cut.reduce(CGPath(rect: bounds, transform: nil)) {
            $0.subtracting($1.path(upright: layer.contentsAreFlipped() ? nil : bounds.height))
        }
        if layer.mask !== mask { layer.mask = mask }
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        if !openings.isEmpty {
            let place = convert(point, from: superview)
            if openings.contains(where: { $0.path().contains(place) }) { return nil }
        }
        return super.hitTest(point)
    }
}
#endif
