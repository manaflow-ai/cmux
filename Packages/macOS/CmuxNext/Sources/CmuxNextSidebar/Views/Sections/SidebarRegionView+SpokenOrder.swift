import AppKit

extension SidebarRegionView {
    /// The accessible children in the order they are drawn: top to bottom, then leading to trailing. An item's view is
    /// added once and only moved by a reorder, so the subviews keep the order they were made in: after a drag reordered
    /// a band's pinned workspaces, the band drew the new order and still spoke the old one.
    override func accessibilityChildren() -> [Any]? {
        guard let children = super.accessibilityChildren() else { return nil }
        func place(_ child: Any) -> NSPoint? { (child as? NSView).map { view in view.convert(view.bounds, to: self) }.map { NSPoint(x: $0.midX, y: $0.midY) } }
        return children.enumerated().sorted { a, b in
            guard let p = place(a.element), let q = place(b.element) else { return a.offset < b.offset }
            return p.y != q.y ? p.y < q.y : p.x != q.x ? p.x < q.x : a.offset < b.offset
        }.map(\.element)
    }
}
