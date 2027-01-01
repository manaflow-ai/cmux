import AppKit

/// `ZStack`: its children layered in order (the last on top), each centered in the stack. The stack
/// is as wide as its widest child (it fills when one fills) and as high as its highest. A child with
/// `position` (`{x, y}` in points, or with `unit: "fraction"` 0...1 of the stack) has its center
/// placed there instead, as SwiftUI's `.position`; an axis it leaves out stays centered. Placed
/// children do not size the stack (a calendar's hour grid sizes it; its events and now line sit on it).
/// A `Particles` child with no `frame` fills the whole stack and does not size it either (a backdrop
/// when it comes first).
final class AppSceneZStackNSView: AppSceneNodeNSView {
    private struct PositionEntry {
        let raw: AppJSON?
        let position: AppScenePosition?
    }

    private var cachedPositions: [ObjectIdentifier: PositionEntry] = [:]
    var onParsePosition: (@MainActor () -> Void)?
    var onChildFrameWrite: (@MainActor () -> Void)?

    /// A `Particles` child with no `frame` of its own.
    private static func isBackdrop(_ child: AppSceneNodeNSView) -> Bool { child is AppSceneParticlesNSView && child.node.props["frame"] == nil }

    private func cachedPosition(for child: AppSceneNodeNSView) -> AppScenePosition? {
        let id = ObjectIdentifier(child)
        let raw = child.node.props["position"]
        if let entry = cachedPositions[id], entry.raw == raw { return entry.position }
        if cachedPositions.count > max(childViews.count * 2, 16) { prunePositionCache() }
        let parsed = Self.position(of: child.node)
        onParsePosition?()
        cachedPositions[id] = PositionEntry(raw: raw, position: parsed)
        return parsed
    }

    private func prunePositionCache() {
        guard cachedPositions.count > childViews.count else { return }
        let active = Set(childViews.map(ObjectIdentifier.init))
        cachedPositions = cachedPositions.filter { active.contains($0.key) }
    }

    override var contentNaturalWidth: CGFloat? {
        var widest: CGFloat = 0
        for child in childViews where !Self.isBackdrop(child) && cachedPosition(for: child) == nil {
            guard let width = child.naturalWidth else { return nil }
            widest = max(widest, width)
        }
        return widest
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        var tallest: CGFloat = 0
        for child in childViews where !Self.isBackdrop(child) && cachedPosition(for: child) == nil {
            tallest = max(tallest, child.height(width: min(child.naturalWidth ?? width, width)))
        }
        return tallest
    }

    override func layoutContent(in rect: CGRect) {
        prunePositionCache()
        for child in childViews {
            let target: CGRect
            if Self.isBackdrop(child) {
                target = rect.integral
            } else {
                let width = min(child.naturalWidth ?? rect.width, rect.width)
                let height = child.height(width: width)
                let center = cachedPosition(for: child)?.center(in: rect) ?? CGPoint(x: rect.midX, y: rect.midY)
                target = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height).integral
            }
            if child.frame != target {
                child.frame = target
                onChildFrameWrite?()
            }
        }
    }

    /// A child's `position`, or nil when it has none (it centers and sizes the stack).
    static func position(of node: AppSceneNode) -> AppScenePosition? {
        guard let object = node.props["position"]?.objectValue else { return nil }
        let position = AppScenePosition(x: object["x"]?.numberValue, y: object["y"]?.numberValue,
                                        fraction: object["unit"]?.stringValue == "fraction")
        return position.x == nil && position.y == nil ? nil : position
    }
}

/// A ZStack child's `position`: its center, in points or as a fraction of the stack; a missing axis centers.
struct AppScenePosition: Equatable {
    var x: Double?
    var y: Double?
    var fraction: Bool

    /// The center in `rect` (the stack's content rect, top-left origin: the view is flipped).
    func center(in rect: CGRect) -> CGPoint {
        func place(_ value: Double?, _ origin: CGFloat, _ length: CGFloat) -> CGFloat {
            guard let value, value.isFinite else { return origin + length / 2 }
            return origin + (fraction ? CGFloat(value) * length : CGFloat(value))
        }
        return CGPoint(x: place(x, rect.minX, rect.width), y: place(y, rect.minY, rect.height))
    }
}
