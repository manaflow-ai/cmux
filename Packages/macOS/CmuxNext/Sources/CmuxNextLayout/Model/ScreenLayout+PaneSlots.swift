/// Pane slots: where each pane is, with any column, row or split id. A key's New Column or New Row shows its column or
/// row under a stand-in id, and the daemon's echo gives it the daemon's id with every pane in the same slot.
extension ScreenLayout {
    /// The largest size change that is no change: the daemon keeps widths and ratios as 32-bit floats, so its echo of
    /// a stand-in's 0.6 is 0.6000000238 (under a thousandth of a point on any screen).
    static let sameSize = 1e-5

    /// Every pane in the same slot as in `other`: the same columns, docks and rows (the trees the user sees: a column
    /// with no rows and one with a single row are the same) by their panes, and the same split shapes and axes. Ids,
    /// widths, heights and ratios may differ.
    func keepsPaneSlots(of other: ScreenLayout) -> Bool {
        switch (self, other) {
        case let (.splits(x), .splits(y)):
            return x.hasSamePaneShape(as: y)
        case let (.columns(x), .columns(y)):
            return x.count == y.count && zip(x, y).allSatisfy { a, b in
                a.dock == b.dock && a.trees.count == b.trees.count && zip(a.trees, b.trees).allSatisfy { $0.hasSamePaneShape(as: $1) }
            }
        default:
            return false
        }
    }

    /// The largest change of a width, a row height (a fraction) or a ratio of the trees the user sees, from `other`
    /// with the same pane slots (``keepsPaneSlots(of:)``).
    func sizeChange(from other: ScreenLayout) -> Double {
        switch (self, other) {
        case let (.splits(x), .splits(y)):
            return x.ratioChange(from: y)
        case let (.columns(x), .columns(y)):
            return zip(x, y).reduce(0) { most, pair in
                let (a, b) = pair
                let rows = a.hasRows ? zip(a.rows, b.rows).map { Double(abs($0.height - $1.height)) / 1000 }.max() ?? 0 : 0
                let ratios = zip(a.trees, b.trees).map { $0.ratioChange(from: $1) }.max() ?? 0
                return max(most, abs(a.width - b.width), rows, ratios)
            }
        default:
            return .infinity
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

    /// The largest ratio change from `other`, a tree of the same shape.
    func ratioChange(from other: SplitNode) -> Double {
        guard case let .split(_, _, x, xa, xb) = self, case let .split(_, _, y, ya, yb) = other else { return 0 }
        return max(abs(x - y), xa.ratioChange(from: ya), xb.ratioChange(from: yb))
    }
}
