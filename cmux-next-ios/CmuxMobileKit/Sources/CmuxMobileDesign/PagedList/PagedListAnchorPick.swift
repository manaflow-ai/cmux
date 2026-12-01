#if os(iOS)
/// The order in which ``PagedListController``'s restore tries the anchored rows after an update (the
/// stack's 450e7e4f, its `candidates` only): the first of them still in the list and in its place is
/// put back where it was on screen.
enum PagedListAnchorPick {
    /// The positions in the anchor (top to bottom on screen, or lowest first for an anchor read from
    /// the bottom), in the order the restore tries them.
    ///
    /// `reading` is the row being read when the list was last laid out (the frame the reader saw): it
    /// comes first, then the rows after it, then those before it, nearest first. A fling carries that
    /// row a few points past the top edge between the frame that drew it and an update landing; it is
    /// still the row the reader was looking at, and the one the frame-shift measure follows. Passing it
    /// over as a row cut by the top edge kept the row under it still instead, so rows inserted right
    /// under it moved it by their own height (stress run 46535783801: `@a1,U-83.0,r'+132.7`, 106 pt).
    ///
    /// Without it, every row in order, less the first when it is cut by the top edge (`straddles`): a
    /// cut row that changes height then keeps the rows below it still (1fe6e275).
    static func candidates(count: Int, reading: Int?, straddles: Bool) -> [Int] {
        guard count > 0 else { return [] }
        if let reading, reading >= 0, reading < count {
            return Array(reading ..< count) + Array((0 ..< reading).reversed())
        }
        return Array((straddles && count > 1 ? 1 : 0) ..< count)
    }
}
#endif
