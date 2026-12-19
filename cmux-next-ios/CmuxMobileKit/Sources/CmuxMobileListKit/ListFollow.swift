/// Whether a list follows its newest row (cmux-next-ios/docs/infinite-lists.md): it does only while it
/// holds that row. A windowed list that left its newest rows on disk shows a newer-edge spinner at the
/// end of the rows it shows, not the newest row: the end of what it shows is not the newest end, so it
/// keeps the reader through an update instead of staying on that end. Following there, an update took
/// no anchor and rows the window brought back below the reader moved them by their whole height
/// (PagedList stress run 48981473317, STRESS-up-fast-huge: the reader moved 5398 pt). Plain values, so
/// the rule is tested without UIKit.
public enum ListFollow {
    /// A list that followed its newest row still does: `newestHeld` when the rows shown end at the
    /// newest row (no newer rows on disk past them).
    public static func follows(newestHeld: Bool) -> Bool {
        newestHeld
    }
}
