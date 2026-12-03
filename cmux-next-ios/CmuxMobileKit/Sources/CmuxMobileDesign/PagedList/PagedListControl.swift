#if os(iOS)
import CoreGraphics

/// Where ``PagedListControl/scrollTo(_:at:animated:completion:)`` puts a row.
public enum PagedListScrollPosition: Sendable, Hashable {
    /// Its top at the list's top edge (under the bars): a new or returned row put first.
    case top
    /// Its middle at the middle of the visible area (Reveal in List).
    case center
    /// Just far enough to show all of it: its top at the top edge when it is above, its bottom at the
    /// visible bottom when it is below, no move when it already shows. A row taller than the visible
    /// area shows its top.
    case visible
}

/// How a scroll asked of ``PagedListControl`` ended. Its completion runs once (a list released
/// mid-scroll ends it ``notHeld``).
public enum PagedListScrollResult: Sendable, Hashable {
    /// The row is where it was asked to be, or as near as the content allows: a row near the end
    /// can't reach the top or the middle, and the scroll stops at the end of the content.
    case arrived
    /// Stopped on the way: the person's finger, the status bar's scroll to top, the newest-rows
    /// jump, or another scroll asked for; refused because one of those owns the offset; or a jump
    /// that could not reach the row (rows sizing on the way kept moving it).
    case interrupted
    /// The list doesn't hold the row: not among the rows it shows (a windowed model's row on disk,
    /// a row not drawn yet, or one removed on the way). Nothing moved for it.
    case notHeld
}

/// Scrolls a ``PagedList`` from its screen and reads where its visible area ends
/// (verify/paged-list.md, "Scrolling from the screen"). Make one per list (`@State`) and attach it
/// with ``PagedList/pagedControl(_:)``.
///
/// A scroll asked from here is the person's own move: the list's shift measure counts it as
/// explained, and the list does not put the row being read back while it runs; the place it ends
/// at is kept from then on. Reduce Motion makes an animated scroll a jump. A row the list doesn't
/// hold is reported (``PagedListScrollResult/notHeld``), not loaded: a screen with a windowed model
/// brings that row into the window first (its model's reader) and asks again.
@MainActor
public final class PagedListControl<ID: Hashable & Sendable> {
    typealias Completion = (PagedListScrollResult) -> Void

    var scroll: ((ID, PagedListScrollPosition, Bool, Completion?) -> Void)?
    var bottom: (() -> CGFloat)?
    var frame: ((ID) -> CGRect?)?
    var focus: ((ID) -> Bool)?
    /// The list it is attached to now (its closures are that list's).
    weak var owner: AnyObject?

    public init() {}

    /// Scrolls row `id` to `position`, then calls `completion` once with how it ended. Before the
    /// list is on screen with its rows, it reports ``PagedListScrollResult/notHeld``.
    public func scrollTo(_ id: ID, at position: PagedListScrollPosition = .top, animated: Bool = true,
                         completion: ((PagedListScrollResult) -> Void)? = nil) {
        guard let scroll else {
            completion?(.notHeld)
            return
        }
        scroll(id, position, animated, completion)
    }

    /// Where the visible area ends (above the tab bar, the keyboard, an accessory), from the top of
    /// the list's bounds, in the same space as ``frame(of:)``. Infinity before the list is attached.
    public var visibleBottom: CGFloat { bottom?() ?? .infinity }

    /// Row `id`'s frame as laid out now, from the top of the list's bounds. That top sits under the
    /// bars: the visible area starts at the list's top content inset, so a row hidden under the bars
    /// can have a positive `minY`. Nil when the list doesn't hold the row.
    public func frame(of id: ID) -> CGRect? { frame?(id) }

    /// Moves VoiceOver to row `id` (a `.layoutChanged` notification with the row's cell), as Reveal in
    /// List does once its scroll ends: call it from ``scrollTo(_:at:animated:completion:)``'s
    /// completion on ``PagedListScrollResult/arrived``. False, and nothing posted, when the list
    /// doesn't hold the row or has no cell for it on screen.
    @discardableResult
    public func accessibilityFocus(_ id: ID) -> Bool { focus?(id) ?? false }
}
#endif
