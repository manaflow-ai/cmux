import AppKit

/// A scene node's backing layer: it keeps the node's own `scale`, `rotation` and `offset`.
///
/// AppKit writes a view's geometry to its layer when the window commits, transform included
/// (identity). So a node was laid out at its offset and drawn at its frame. An identity written
/// here means "at rest", and a node's rest is `placed`.
///
/// AppKit paints only the layers it makes itself, so this one asks its view for its colors: a shape
/// that is never painted is opaque black.
nonisolated final class AppSceneNodeLayer: CALayer {
    /// The node's own transform (``AppSceneNodeNSView/layoutDecorations()``).
    var placed = CATransform3DIdentity {
        didSet { super.transform = placed }
    }

    override init() { super.init() }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? AppSceneNodeLayer { placed = other.placed }
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var transform: CATransform3D {
        get { super.transform }
        set { super.transform = CATransform3DIsIdentity(newValue) ? placed : newValue }
    }

    override func display() {
        guard Thread.isMainThread, let view = delegate as? NSView else { return }
        // main-proof: guarded by Thread.isMainThread above (Core Animation draws a view's layer in the main thread's commit)
        MainActor.assumeIsolated {
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.updateLayer() }
        }
    }

    override func setAffineTransform(_ transform: CGAffineTransform) {
        self.transform = CATransform3DMakeAffineTransform(transform)
    }
}
