import CoreGraphics
import Foundation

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

    nonisolated deinit {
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

        guard let reply else {
            invalidate()
            return nil
        }
        self.root = root
        self.viewport = wireViewport
        self.style = wireStyle
        return LayoutTreeWireUpdate(reply: reply, seeded: seeded)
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
