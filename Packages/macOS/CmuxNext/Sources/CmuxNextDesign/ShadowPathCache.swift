public import QuartzCore

/// Memoizes an explicit `CGPath` `shadowPath` for a `CALayer` so WindowServer skips offscreen
/// alpha-channel shadow rasterization without reallocating `CGPath`s on unchanged layouts.
public nonisolated struct ShadowPathCache: Sendable {
    private var lastRect: CGRect?
    private var lastCorner: CGFloat?

    public init() {}

    /// Updates `layer.shadowPath` to a rounded rect matching `rect ?? layer.bounds` and `cornerRadius`
    /// (clamped to half the shorter side) only when `active`, rect, or clamped corner radius changed.
    /// Returns `true` when `shadowPath` was rebuilt.
    @MainActor
    @discardableResult
    public mutating func update(
        layer: CALayer,
        active: Bool = true,
        rect: CGRect? = nil,
        cornerRadius: CGFloat
    ) -> Bool {
        let bounds = rect ?? layer.bounds
        guard active, bounds.width > 0, bounds.height > 0 else {
            if layer.shadowPath != nil { layer.shadowPath = nil }
            lastRect = nil
            lastCorner = nil
            return false
        }
        let radius = min(max(cornerRadius, 0), min(bounds.width, bounds.height) / 2)
        if lastRect == bounds, lastCorner == radius, layer.shadowPath != nil { return false }
        lastRect = bounds
        lastCorner = radius
        layer.shadowPath = radius > 0
            ? CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
            : CGPath(rect: bounds, transform: nil)
        return true
    }
}
