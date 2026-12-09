public import AppKit

/// A pane's content view that can wait for the view of its selected tab: a pane of a workspace not shown since launch
/// has a selected tab and no view for it yet, because that view is made on a later frame (one new page or surface a
/// frame). Until then the pane shows its tab row over an empty content area.
@MainActor
public protocol PaneFirstShowPending: NSView {
    /// The pane has a selected tab and has shown no view for it yet.
    var awaitsFirstShow: Bool { get }
    /// Runs `body` once the pane shows a view: now when it waits for none.
    func whenFirstShown(_ body: @escaping () -> Void)
}

/// The panes in `root`'s shown part that wait for the view of their selected tab (``PaneFirstShowPending``).
/// A window that shows such a workspace as it is shows empty panes under their tab rows: no page is in the view tree
/// yet, so ``UnpaintedPages`` finds nothing to wait for. O(the views above the panes).
@MainActor
public struct UnshownPanes {
    public let panes: [any PaneFirstShowPending]

    public init(in root: NSView) {
        var found: [any PaneFirstShowPending] = []
        // Neither a root nor a pane not laid out yet (a workspace built in this turn) has a place to clip by.
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                guard let pane = child as? any PaneFirstShowPending else {
                    visit(child)
                    continue
                }
                if pane.awaitsFirstShow, !clips || child.bounds.isEmpty || child.convert(child.bounds, to: root).intersects(root.bounds) { found.append(pane) }
            }
        }
        visit(root)
        panes = found
    }

    /// Runs `body` once every pane showed a view (now with none), and `each` with each pane as it does.
    public func whenShown(each: @escaping (NSView) -> Void = { _ in }, _ body: @escaping () -> Void) {
        var left = panes.count
        guard left > 0 else { return body() }
        for pane in panes {
            pane.whenFirstShown { [weak pane] in
                if let pane { each(pane) }
                left -= 1
                if left == 0 { body() }
            }
        }
    }
}
