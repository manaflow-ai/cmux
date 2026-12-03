import CmuxDomain
import CmuxPagedList
import Observation

/// How many rows a list keeps in memory. Rows beyond the window live on disk and come back as
/// the reader scrolls to them, so a list of any length costs the same memory.
public enum ListMemory {
    /// Lists of rows with a line or two of text.
    public static let rows = PagedListMemory.window(200)
}

/// A repository as the list component's source: the one place the domain's paging types meet
/// CmuxPagedList's.
@MainActor
final class RepositorySource<Item: Identifiable & Equatable & Sendable & Codable>: PagedListSource where Item.ID: Sendable {
    private let repository: any PagedRepository<Item>

    init(_ repository: any PagedRepository<Item>) {
        self.repository = repository
    }

    func page(after cursor: String?) async throws -> PagedListPage<Item> {
        let page = try await repository.page(after: cursor)
        return PagedListPage(items: page.items, nextCursor: page.nextCursor)
    }

    func changes() -> AsyncStream<[PagedListChange<Item>]> {
        let upstream = repository.changes()
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                for await batch in upstream {
                    continuation.yield(batch.map(Self.convert))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func firstPageNow() -> PagedListPage<Item>? {
        repository.cachedFirstPage().map { PagedListPage(items: $0.items, nextCursor: $0.nextCursor) }
    }

    private static func convert(_ change: ListChange<Item>) -> PagedListChange<Item> {
        switch change {
        case let .newest(items): .newest(items)
        case let .update(items): .update(items)
        case let .remove(ids): .remove(ids)
        case let .move(id, after): .move(id, after: after)
        }
    }
}

/// One paged, live list for a screen: the list model plus the source that feeds it.
///
/// A screen makes one per list (`@State`), shows `PagedList(feed.model) { … }` and runs it with
/// `.task { await feed.run() }`. Every growing list in the app goes through here, so every one
/// pages by cursor, holds a bounded window in memory and follows live changes without moving what
/// the reader sees.
@MainActor
@Observable
public final class PagedFeed<Item: Identifiable & Equatable & Sendable & Codable> where Item.ID: Sendable {
    public let model: PagedListModel<Item>
    @ObservationIgnored private let source: RepositorySource<Item>

    /// Generic on purpose: a refining port (`any ChiefRepository`) opens into `Repository` here.
    /// Converting it to `any PagedRepository<Chief>` at the call site fails in the compiler.
    public init<Repository: PagedRepository<Item>>(
        _ repository: Repository,
        direction: PagedListDirection = .down,
        memory: PagedListMemory = ListMemory.rows
    ) {
        let source = RepositorySource<Item>(repository)
        self.source = source
        model = PagedListModel(direction: direction, source: source, memory: memory)
    }

    /// Reads the first page and then follows live changes until the screen's task is cancelled.
    public func run() async {
        async let following: Void = model.listen()
        await model.loadFirst()
        await following
    }

    /// Pull to refresh: reads the first page again over the rows shown.
    public func refresh() async {
        await model.loadFirst()
    }
}
