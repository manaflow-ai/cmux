import Foundation

/// One page of a list that is read by cursor, newest first.
public struct Page<Item: Sendable>: Sendable {
    public var items: [Item]
    /// The cursor of the next (older) page. Nil: this was the last page.
    public var nextCursor: String?

    public init(items: [Item], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }

    public static var empty: Self { Self(items: [], nextCursor: nil) }
}

extension Page: Equatable where Item: Equatable {}

/// A change to rows a repository already served, as it happens. Positions are by id in
/// newest-first order. A list drops a change about rows it has not read; the row shows with its
/// current value when its page is read.
public enum ListChange<Item: Identifiable & Sendable>: Sendable where Item.ID: Sendable {
    /// Rows that arrived at the newest end, newest first. A row already shown moves there.
    case newest([Item])
    /// New values for rows already shown, in place.
    case update([Item])
    case remove([Item.ID])
    /// A row moved right after (older than) `after`, or to the newest end (nil).
    case move(Item.ID, after: Item.ID?)
}

/// A list a screen reads page by page and then follows live.
///
/// Every growing list in the app is read through this one shape, so one list component
/// (CmuxPagedList) can page it, keep a bounded window of it in memory and spill the rest to disk.
/// A repository never hands a screen "all rows".
@MainActor
public protocol PagedRepository<Item>: AnyObject {
    associatedtype Item: Identifiable & Equatable & Sendable & Codable where Item.ID: Sendable

    /// The page after `cursor` (nil: the first, newest page).
    func page(after cursor: String?) async throws -> Page<Item>

    /// Changes to rows already served, until the stream ends.
    func changes() -> AsyncStream<[ListChange<Item>]>

    /// The first page when it is already on the phone (the last one seen, kept on disk): the list
    /// draws it in its first frame and refreshes over it. Nil: the list shows its loading state.
    func cachedFirstPage() -> Page<Item>?
}

extension PagedRepository {
    public func changes() -> AsyncStream<[ListChange<Item>]> { AsyncStream { $0.finish() } }
    public func cachedFirstPage() -> Page<Item>? { nil }
}

/// A failure a screen can show: what happened, in words a person reads. Never a raw error.
public struct UserFacingError: Error, Sendable, Equatable {
    public var title: String
    public var message: String?
    /// Whether trying again can help.
    public var isRetryable: Bool

    public init(title: String, message: String? = nil, isRetryable: Bool = true) {
        self.title = title
        self.message = message
        self.isRetryable = isRetryable
    }
}
