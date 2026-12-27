import QuartzCore

/// Memoizes an explicit `CGPath` `shadowPath` for a `CALayer` so WindowServer skips offscreen
/// alpha-mask rasterization every frame without re-allocating paths on unchanged layouts.
struct TabShadowPathCache {
    private var lastSize: CGSize?
    private var lastCorner: CGFloat?

    mutating func update(layer: CALayer, active: Bool, keepWhenAssigned: Bool = false, cornerRadius: CGFloat) {
        guard active || (keepWhenAssigned && layer.shadowPath != nil) else {
            if layer.shadowPath != nil {
                layer.shadowPath = nil
                lastSize = nil
                lastCorner = nil
            }
            return
        }
        let b = layer.bounds
        guard b.width > 0, b.height > 0 else {
            layer.shadowPath = nil
            lastSize = nil
            lastCorner = nil
            return
        }
        let r = min(max(cornerRadius, 0), min(b.width, b.height) / 2)
        if lastSize == b.size, lastCorner == r, layer.shadowPath != nil { return }
        lastSize = b.size
        lastCorner = r
        layer.shadowPath = r > 0 ? CGPath(roundedRect: b, cornerWidth: r, cornerHeight: r, transform: nil)
            : CGPath(rect: b, transform: nil)
    }
}
