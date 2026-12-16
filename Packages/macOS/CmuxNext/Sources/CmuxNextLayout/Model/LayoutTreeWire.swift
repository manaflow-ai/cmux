import CoreGraphics
import Foundation

/// The rectangle used by `cmux_layout_reducer`'s incremental split-tree wire.
struct LayoutTreeWireRect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        w = rect.size.width
        h = rect.size.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

struct LayoutTreeWireSize: Codable, Equatable {
    var width: Double
    var height: Double
}

struct LayoutTreeWireStyle: Codable, Equatable {
    var minimumPane: LayoutTreeWireSize
    var dividerThickness: Double
    var dividerHitThickness: Double
    var scale: Double

    init(style: LayoutStyle, scale: CGFloat) {
        minimumPane = LayoutTreeWireSize(width: style.minimumPaneSize.width, height: style.minimumPaneSize.height)
        dividerThickness = style.dividerThickness
        dividerHitThickness = style.effectiveDividerHitThickness
        self.scale = scale
    }
}

struct LayoutTreeWireRequest: Encodable {
    var handle: String
    var root: SplitNode?
    var viewport: LayoutTreeWireRect
    var style: LayoutTreeWireStyle
}

struct LayoutTreeWireRatioRequest: Encodable {
    var handle: String
    var split: SplitID
    var ratio: Double
}

struct LayoutTreeWireResizeRequest: Encodable {
    var handle: String
    var viewport: LayoutTreeWireRect
}

struct LayoutTreeWireHandleRequest: Encodable {
    var handle: String
}

struct LayoutTreeWirePaneChange: Decodable {
    var pane: PaneID
    var rect: LayoutTreeWireRect
}

struct LayoutTreeWireDivider: Decodable {
    var id: SplitID
    var axis: SplitAxis
    var frame: LayoutTreeWireRect
    var hitFrame: LayoutTreeWireRect
    var container: LayoutTreeWireRect
    var minimumA: Double
    var minimumB: Double

    private enum CodingKeys: String, CodingKey {
        case id, axis, frame
        case hitFrame = "hit_frame"
        case container
        case minimumA = "minimum_a"
        case minimumB = "minimum_b"
    }

    var geometry: DividerGeometry {
        DividerGeometry(id: id, axis: axis, frame: frame.cgRect, hitFrame: hitFrame.cgRect,
                        container: container.cgRect, minimumA: minimumA, minimumB: minimumB)
    }
}

struct LayoutTreeWireOps: Decodable {
    var visits: UInt64
    var minimumUpdates: UInt64
    var frameApplies: UInt64
}

struct LayoutTreeWireReply: Decodable {
    var panes: [LayoutTreeWirePaneChange]
    var dividers: [LayoutTreeWireDivider]
    var removedPanes: [PaneID]
    var removedDividers: [SplitID]
    var generation: UInt64
    var ops: LayoutTreeWireOps

    static let empty = LayoutTreeWireReply(panes: [], dividers: [], removedPanes: [], removedDividers: [], generation: 0,
                                            ops: LayoutTreeWireOps(visits: 0, minimumUpdates: 0, frameApplies: 0))

    private init(panes: [LayoutTreeWirePaneChange], dividers: [LayoutTreeWireDivider], removedPanes: [PaneID],
                 removedDividers: [SplitID], generation: UInt64, ops: LayoutTreeWireOps) {
        self.panes = panes
        self.dividers = dividers
        self.removedPanes = removedPanes
        self.removedDividers = removedDividers
        self.generation = generation
        self.ops = ops
    }

    func applying(to geometry: ScreenGeometry, viewport: CGSize, seeded: Bool) -> ScreenGeometry? {
        guard removedPanes.isEmpty, removedDividers.isEmpty else { return nil }
        var next = geometry
        if seeded {
            let paneIDs = Set(panes.map(\.pane))
            guard paneIDs == Set(next.panes.keys) else { return nil }
            let dividerIDs = Set(dividers.map(\.id))
            guard dividerIDs == Set(next.dividers.map(\.id)) else { return nil }
        }
        for change in panes {
            guard next.panes[change.pane] != nil else { return nil }
            next.panes[change.pane] = change.rect.cgRect
        }
        var changed = Dictionary(uniqueKeysWithValues: dividers.map { ($0.id, $0.geometry) })
        let existingDividerIDs = Set(next.dividers.map(\.id))
        guard Set(changed.keys).isSubset(of: existingDividerIDs) else { return nil }
        next.dividers = next.dividers.map { changed.removeValue(forKey: $0.id) ?? $0 }
        guard changed.isEmpty else { return nil }
        if !seeded {
            next.viewport = viewport
            next.contentWidth = viewport.width
            next.stripWidth = viewport.width
            next.stripHeight = viewport.height
            next.uncoveredMaxX = viewport.width
            next.uncoveredMaxY = viewport.height
            next.clipMaxX = viewport.width
            next.clipMaxY = viewport.height
        }
        return next
    }
}

struct LayoutTreeWireFreeReply: Decodable {
    var removed: Bool
}

struct LayoutTreeWireUpdate {
    var reply: LayoutTreeWireReply
    var seeded: Bool
}

/// Stateful Swift owner for one Rust `LayoutTree` handle. The state is deliberately discarded when the layout
/// leaves the split-only surface, so the existing Swift geometry remains the source of truth for every unsupported
/// surface.
final class LayoutTreeWireState {
    private let handle = "cmux-layout-tree-\(UUID().uuidString.lowercased())"
    private(set) var root: SplitNode?
    private(set) var viewport: LayoutTreeWireRect?
    private(set) var style: LayoutTreeWireStyle?

    deinit {
        let _: LayoutTreeWireFreeReply? = LayoutRules.call("layout_tree_free", LayoutTreeWireHandleRequest(handle: handle))
    }

    func update(root: SplitNode, viewport: CGRect, style: LayoutStyle, scale: CGFloat) -> LayoutTreeWireUpdate? {
        let wireViewport = LayoutTreeWireRect(viewport)
        let wireStyle = LayoutTreeWireStyle(style: style, scale: scale)
        let seeded: Bool
        let reply: LayoutTreeWireReply?

        if let oldRoot = self.root, oldRoot.hasSameShape(as: root), self.style == wireStyle {
            seeded = false
            var last = LayoutTreeWireReply.empty
            for (split, ratio) in ratioChanges(from: oldRoot, to: root) {
                guard let next: LayoutTreeWireReply = LayoutRules.call(
                    "layout_tree_set_ratio", LayoutTreeWireRatioRequest(handle: handle, split: split, ratio: ratio)
                ) else {
                    invalidate()
                    return nil
                }
                last = next
            }
            if self.viewport != wireViewport {
                guard let next: LayoutTreeWireReply = LayoutRules.call(
                    "layout_tree_resize", LayoutTreeWireResizeRequest(handle: handle, viewport: wireViewport)
                ) else {
                    invalidate()
                    return nil
                }
                last = next
            }
            reply = last
        } else {
            seeded = true
            let operation = self.root == nil ? "layout_tree_new" : "layout_tree_seed"
            reply = LayoutRules.call(operation, LayoutTreeWireRequest(handle: handle, root: root, viewport: wireViewport, style: wireStyle))
            if reply == nil {
                invalidate()
                return nil
            }
        }

        self.root = root
        self.viewport = wireViewport
        self.style = wireStyle
        return LayoutTreeWireUpdate(reply: reply!, seeded: seeded)
    }

    func invalidate() {
        let _: LayoutTreeWireFreeReply? = LayoutRules.call("layout_tree_free", LayoutTreeWireHandleRequest(handle: handle))
        root = nil
        viewport = nil
        style = nil
    }

    private func ratioChanges(from old: SplitNode, to new: SplitNode) -> [(SplitID, Double)] {
        switch (old, new) {
        case (.leaf, .leaf):
            return []
        case let (.split(oldID, oldAxis, oldRatio, oldA, oldB), .split(newID, newAxis, newRatio, newA, newB)):
            guard oldID == newID, oldAxis == newAxis else { return [] }
            var result: [(SplitID, Double)] = oldRatio == newRatio ? [] : [(newID, newRatio)]
            result.append(contentsOf: ratioChanges(from: oldA, to: newA))
            result.append(contentsOf: ratioChanges(from: oldB, to: newB))
            return result
        default:
            return []
        }
    }
}

extension ScreenContentView {
    /// Incremental Rust geometry is valid for the plain split surface only. The full Swift path remains the fallback
    /// for columns, row previews, canvas and floating panes, and for any wire failure.
    var layoutTreeWireSupported: Bool {
        guard case .splits = layout, canvasGeometry == nil, floatState.shown.isEmpty, rowDragPreview == nil else { return false }
        let style = context.style
        guard style.verticalDividerThickness == nil || style.verticalDividerThickness == style.dividerThickness else { return false }
        return true
    }

    func incrementalLayoutGeometry(_ shown: ScreenLayout, style: LayoutStyle, scale: CGFloat,
                                   previous: ScreenGeometry) -> ScreenGeometry? {
        guard layoutTreeWireSupported, case let .splits(root) = shown else {
            layoutTreeWireState?.invalidate()
            layoutTreeWireState = nil
            return nil
        }
        if layoutTreeWireState == nil { layoutTreeWireState = LayoutTreeWireState() }
        guard let update = layoutTreeWireState?.update(root: root, viewport: CGRect(origin: .zero, size: bounds.size),
                                                       style: style, scale: scale) else {
            layoutTreeWireState = nil
            return nil
        }
        let baseline = update.seeded ? ScreenGeometry.compute(shown, viewport: bounds.size, style: style, scale: scale) : previous
        guard let geometry = update.reply.applying(to: baseline, viewport: bounds.size, seeded: update.seeded) else {
            layoutTreeWireState?.invalidate()
            layoutTreeWireState = nil
            return nil
        }
        return geometry
    }
}
