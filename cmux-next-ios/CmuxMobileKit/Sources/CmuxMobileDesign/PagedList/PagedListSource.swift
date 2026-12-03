import Foundation

/// A change to rows a ``PagedListSource`` already served, as it happens (a live list: new rows,
/// edits, rows inserted in the middle, removals, moves). Positions are by id in newest-first order;
/// a change about rows the list hasn't read (outside its loaded pages) is dropped, and the row shows
/// with its current value when its page is read.
public enum PagedListChange<Item: Identifiable & Sendable>: Sendable where Item.ID: Sendable {
    /// Rows that arrived at the newest end (newest first). A row already shown moves there.
    case newest([Item])
    /// Rows inserted right after (older than) `after`, newest first.
    case insert([Item], after: Item.ID)
    /// New values for rows shown, in place.
    case update([Item])
    case remove([Item.ID])
    /// A row moved right after (older than) `after`, or to the newest end (nil).
    case move(Item.ID, after: Item.ID?)
    /// The older edge changed outside a page read (a window that grew past the rows it sent as
    /// changes, or one read again from the start): more rows follow, read with `cursor`, or (nil)
    /// none do.
    case olderEdge(cursor: String?)
}

/// Where a ``PagedListModel`` reads from: pages by cursor and, for a live list, its changes. Screens
/// adapt their backend to it; tests and the stress bench inject a mock (dependency injection), so the
/// same list is measured under any load (verify/paged-list.md, "Stress bench").
@MainActor
public protocol PagedListSource<Item>: AnyObject {
    associatedtype Item: Identifiable & Equatable & Sendable where Item.ID: Sendable
    /// The page after `cursor` (nil: the first, newest page).
    func page(after cursor: String?) async throws -> PagedListPage<Item>
    /// The changes to rows already served, in order, until the stream ends. A source that never
    /// changes returns a finished stream.
    func changes() -> AsyncStream<[PagedListChange<Item>]>
    /// The first page when the source already holds it on the phone (a store, the app's state),
    /// read once as the ``PagedListModel`` is made: the model starts loaded with it, so the list
    /// draws its rows in its first frame (a sheet sliding up, a push) instead of a loading state.
    /// ``PagedListModel/loadFirst()`` still reads ``page(after:)`` later, over the rows shown, as a
    /// refresh does. Nil (the default) for a source that reads over the network: the first page
    /// loads from the screen's `.task`.
    func firstPageNow() -> PagedListPage<Item>?
    /// The row the reader is on (the list reports it as it scrolls), for a source that reads
    /// around the reader (a window it pages against a Mac). Nothing by default.
    func reading(_ id: Item.ID?)
    /// A first-page read while rows show (a refresh, a screen shown again): a source that keeps
    /// what it served and brings its changes through ``changes()`` checks it in place and returns
    /// true, and the model reads no first page over the rows. False (the default): the model reads
    /// the first page with ``page(after:)``.
    func refreshInPlace() async throws -> Bool
}

extension PagedListSource {
    public func changes() -> AsyncStream<[PagedListChange<Item>]> { AsyncStream { $0.finish() } }
    public func firstPageNow() -> PagedListPage<Item>? { nil }
    public func reading(_ id: Item.ID?) {}
    public func refreshInPlace() async throws -> Bool { false }
}
