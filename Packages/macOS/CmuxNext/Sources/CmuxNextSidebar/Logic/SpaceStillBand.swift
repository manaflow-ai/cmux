import CoreGraphics

/// The rows at the top of the list that every space shows: the leading blocks whose sections hold no item of one
/// space (the Chief's top section). A space swipe or switch holds them still while the pages move under them, as Arc
/// holds its favorites (Lucas 2026-12-04: the Chief "never changes").
nonisolated struct SpaceStillBand: Equatable {
    /// The still rows.
    var keys: Set<SidebarRowKey>
    /// The bottom of the last still row, in the list's (flipped) coordinates.
    var bottom: CGFloat
    /// The top of the first row that moves; nil when every row is still.
    var next: CGFloat?

    /// Where the still rows end and the pages begin: halfway between the two, so neither row is cut.
    var cut: CGFloat { next.map { (bottom + $0) / 2 } ?? bottom }

    /// The band of `rows`; `shared` says if a block's section (its document section id) shows in every space. Nil
    /// when the first row moves.
    init?(rows: [SidebarRow], shared: (String) -> Bool) {
        var keys = Set<SidebarRowKey>(), bottom: CGFloat = 0, next: CGFloat?
        for row in rows.sorted(by: { $0.y < $1.y }) {
            if case let .block(id) = row.key, shared(id) {
                keys.insert(row.key)
                bottom = max(bottom, row.maxY)
                continue
            }
            next = row.y
            break
        }
        guard !keys.isEmpty else { return nil }
        (self.keys, self.bottom, self.next) = (keys, bottom, next)
    }

    /// Whether `section` shows the same in every space: it is in no one space, and it is not Pinned, whose links, tabs
    /// and apps each keep the space they were pinned in (`LayoutItemRef.belongsToASpace`). The top section's items
    /// keep none: its Chief (`app:cmux/home`) shows in every space.
    @MainActor static func isShared(_ section: LayoutSection) -> Bool {
        section.room == nil && section.id != SidebarLayoutDocument.pinnedSectionID
    }
}
