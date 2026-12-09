import CoreGraphics

/// A band item's fill in its row frame: what its drag card, landing slot and drop slot take, so a dragged pinned row
/// keeps the padding of a dragged workspace row. A list row's fill (`pill`) is inset `SidebarStyle.horizontalInset`
/// on both sides of its frame, where a list workspace row's frame (its fill) sits; a tile, chip or favorite fills its frame.
extension SidebarItemRowView.Style {
    /// The fill is inset `SidebarStyle.horizontalInset` in the row's frame (`SidebarItemRowView.layout`).
    var insetsFill: Bool { self == .list || self == .builtIn }
}

extension SidebarItemRowView {
    /// The fill's frame in this view (the `pill` a list row draws, the whole tile otherwise).
    var fillFrame: CGRect { Self.fillFrame(of: bounds, insets: style.insetsFill) }

    /// `frame` less the row inset on both sides when `insets`; never narrower than zero.
    static func fillFrame(of frame: CGRect, insets: Bool) -> CGRect {
        guard insets else { return frame }
        let inset = SidebarStyle.horizontalInset
        return CGRect(x: frame.minX + inset, y: frame.minY, width: max(0, frame.width - inset * 2), height: frame.height)
    }
}

extension SidebarRegionRow {
    /// The fill of the item this row places, in the region: a list row (`.item`, drawn `.list` or `.builtIn`) is
    /// inset as its view's `fillFrame`; a tile or chip fills its frame.
    var fillFrame: CGRect {
        if case .item = kind { return SidebarItemRowView.fillFrame(of: frame, insets: true) }
        return frame
    }
}
