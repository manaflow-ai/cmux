/// Pane slots: where each pane is, with any column, row or split id. A key's New Column or New Row shows its column or
/// row under a stand-in id, and the daemon's echo gives it the daemon's id with every pane in the same slot.
extension ScreenLayout {
    /// Every pane in the same slot as in `other`: the same columns, docks and rows by their panes, and the same split
    /// shapes and axes. Ids, widths, heights and ratios may differ.
    func keepsPaneSlots(of other: ScreenLayout) -> Bool {
        switch (self, other) {
        case let (.splits(x), .splits(y)):
            return x.hasSamePaneShape(as: y)
        case let (.columns(x), .columns(y)):
            return x.count == y.count && zip(x, y).allSatisfy { a, b in
                a.dock == b.dock && a.rows.count == b.rows.count && a.root.hasSamePaneShape(as: b.root)
                    && zip(a.rows, b.rows).allSatisfy { $0.root.hasSamePaneShape(as: $1.root) }
            }
        default:
            return false
        }
    }
}

extension SplitNode {
    /// Same leaves and axes in the same places, with any split ids; ratios may differ.
    func hasSamePaneShape(as other: SplitNode) -> Bool {
        switch (self, other) {
        case let (.leaf(x), .leaf(y)):
            return x == y
        case let (.split(_, xAxis, _, xa, xb), .split(_, yAxis, _, ya, yb)):
            return xAxis == yAxis && xa.hasSamePaneShape(as: ya) && xb.hasSamePaneShape(as: yb)
        default:
            return false
        }
    }
}
