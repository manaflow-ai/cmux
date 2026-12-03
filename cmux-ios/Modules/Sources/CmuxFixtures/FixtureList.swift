import CmuxDomain
import Foundation

/// How a fixture behaves, so every state of a screen can be shown and tested.
public enum FixtureScenario: String, Sendable, CaseIterable {
    /// Plenty of rows, enough to page many times.
    case populated
    /// Signed in, nothing anywhere.
    case empty
    /// Every read fails.
    case failing
    /// Reads take seconds, so loading states stay on screen.
    case slow
    /// Not signed in.
    case signedOut
}

/// An in-memory paged list. Rows are kept newest first; a cursor is the offset of the next page.
@MainActor
public class FixtureList<Item: Identifiable & Equatable & Sendable & Codable>: PagedRepository where Item.ID: Sendable {
    public private(set) var rows: [Item]
    public var pageSize: Int
    public var latency: Duration
    public var failure: UserFacingError?
    /// How many pages were read, for tests.
    public private(set) var pagesRead = 0
    private var listeners: [UUID: AsyncStream<[ListChange<Item>]>.Continuation] = [:]

    public init(rows: [Item], pageSize: Int = 50, latency: Duration = .zero, failure: UserFacingError? = nil) {
        self.rows = rows
        self.pageSize = pageSize
        self.latency = latency
        self.failure = failure
    }

    public func page(after cursor: String?) async throws -> Page<Item> {
        if latency > .zero { try await Task.sleep(for: latency) }
        if let failure { throw failure }
        pagesRead += 1
        let start = cursor.flatMap(Int.init) ?? 0
        guard start < rows.count else { return .empty }
        let end = min(start + pageSize, rows.count)
        return Page(items: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil)
    }

    public func changes() -> AsyncStream<[ListChange<Item>]> {
        let id = UUID()
        return AsyncStream { continuation in
            listeners[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.listeners[id] = nil }
            }
        }
    }

    // MARK: Edits (each one reaches every listening list)

    public func insertNewest(_ item: Item) {
        rows.removeAll { $0.id == item.id }
        rows.insert(item, at: 0)
        emit([.newest([item])])
    }

    public func update(_ id: Item.ID, _ change: (inout Item) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        change(&rows[index])
        emit([.update([rows[index]])])
    }

    public func remove(_ id: Item.ID) {
        guard rows.contains(where: { $0.id == id }) else { return }
        rows.removeAll { $0.id == id }
        emit([.remove([id])])
    }

    private func emit(_ changes: [ListChange<Item>]) {
        for listener in listeners.values { listener.yield(changes) }
    }
}
