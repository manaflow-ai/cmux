import Foundation

/// A Chief: a long-lived conversation with the agent that runs the person's work, in Cloud or on
/// one of their Macs.
public struct Chief: Identifiable, Sendable, Equatable, Codable {
    public enum Home: Sendable, Equatable, Codable {
        case cloud
        case mac(id: Mac.ID, name: String)
    }

    public var id: String
    public var name: String
    public var home: Home
    /// The last message's text, already reduced to a preview. Nil: no message yet.
    public var preview: String?
    public var lastActivity: Date?
    public var unreadCount: Int
    /// The Chief asked something and waits for the person.
    public var needsYou: Bool
    public var isTyping: Bool
    public var isMuted: Bool
    /// Pinned by the person: the list draws it as a tile above its rows.
    public var isPinned: Bool
    /// The account's main Chief: its row is tagged "Main".
    public var isMain: Bool
    /// The Chief's own avatar text ("C"). Nil: the list draws the name's initials.
    public var avatar: String?

    public init(
        id: String, name: String, home: Home, preview: String? = nil, lastActivity: Date? = nil,
        unreadCount: Int = 0, needsYou: Bool = false, isTyping: Bool = false, isMuted: Bool = false,
        isPinned: Bool = false, isMain: Bool = false, avatar: String? = nil
    ) {
        self.id = id
        self.name = name
        self.home = home
        self.preview = preview
        self.lastActivity = lastActivity
        self.unreadCount = unreadCount
        self.needsYou = needsYou
        self.isTyping = isTyping
        self.isMuted = isMuted
        self.isPinned = isPinned
        self.isMain = isMain
        self.avatar = avatar
    }

    public var isUnread: Bool { unreadCount > 0 }
}

/// What a person can do to a Chief from the list. A repository offers each one per Chief
/// (``ChiefRepository/offers(_:for:)``); the list shows only the ones offered, so it never draws a
/// control that does nothing.
public enum ChiefListAction: Sendable, Hashable, CaseIterable {
    /// Mark as Read and Mark as Unread.
    case read
    /// Pin and Unpin.
    case pin
    /// Hide Alerts and Show Alerts.
    case alerts
    /// Delete Conversation from List: the Chief leaves this phone's list until a newer message.
    case hide
}

/// The account's Chiefs: the pinned ones first, in the person's pin order, then the others,
/// newest activity first.
@MainActor
public protocol ChiefRepository: PagedRepository where Item == Chief {
    /// Starts a new Chief and returns it. Instant: no form.
    func create() async throws(UserFacingError) -> Chief
    func rename(_ id: Chief.ID, to name: String) async throws(UserFacingError)
    func delete(_ id: Chief.ID) async throws(UserFacingError)
    func setMuted(_ muted: Bool, for id: Chief.ID) async throws(UserFacingError)
    func markRead(_ id: Chief.ID) async

    /// Whether the list offers `action` on `chief`. Default: only ``ChiefListAction/alerts``.
    func offers(_ action: ChiefListAction, for chief: Chief) -> Bool
    /// The person's Mark as Unread: the Chief counts at least one unread until it is read.
    func markUnread(_ id: Chief.ID) async throws(UserFacingError)
    /// Pins or unpins a Chief. A pinned Chief moves to the pinned run at the head of the list.
    func setPinned(_ pinned: Bool, for id: Chief.ID) async throws(UserFacingError)
    /// Delete Conversation from List: the Chief leaves this account's list on this phone (the
    /// repository reports it removed) until a newer message comes or ``showHidden()``. Nothing is
    /// deleted anywhere else.
    func hide(_ id: Chief.ID) async throws(UserFacingError)
    /// How many Chiefs ``hide(_:)`` keeps off the list now, as it changes.
    func hiddenCount() -> AsyncStream<Int>
    /// Show Hidden Conversations: every hidden Chief lists again.
    func showHidden() async
    /// The Chiefs whose name or newest message contains `text`, in the list's order. Default:
    /// ``ChiefSearchList`` over this repository's own pages.
    func search(_ text: String) -> any PagedRepository<Chief>
}

extension ChiefRepository {
    public func offers(_ action: ChiefListAction, for chief: Chief) -> Bool { action == .alerts }

    // A repository offers these (``offers(_:for:)``) only once it has them; until then the list
    // never calls them, and a call says so instead of pretending the change was made.
    public func markUnread(_ id: Chief.ID) async throws(UserFacingError) {
        throw UserFacingError(title: "Couldn't mark as unread", isRetryable: false)
    }

    public func setPinned(_ pinned: Bool, for id: Chief.ID) async throws(UserFacingError) {
        throw UserFacingError(title: pinned ? "Couldn't pin" : "Couldn't unpin", isRetryable: false)
    }

    public func hide(_ id: Chief.ID) async throws(UserFacingError) {
        throw UserFacingError(title: "Couldn't delete from the list", isRetryable: false)
    }

    public func hiddenCount() -> AsyncStream<Int> {
        AsyncStream { continuation in
            continuation.yield(0)
            continuation.finish()
        }
    }

    public func showHidden() async {}

    public func search(_ text: String) -> any PagedRepository<Chief> { ChiefSearchList(self, matching: text) }
}

/// A search over another Chief list's pages: the rows whose name or newest message contains the
/// text, in that list's order. It reads on until a page has a match, so a search over the top of a
/// long list waits for the rest before it says there is none.
@MainActor
public final class ChiefSearchList: PagedRepository {
    public typealias Item = Chief

    private let needle: String
    private let read: @MainActor (String?) async throws -> Page<Chief>
    private let follow: @MainActor () -> AsyncStream<[ListChange<Chief>]>
    /// Pages read for one answer before it hands back what it has (the list asks again).
    private static let pagesPerRead = 40

    public init<Base: PagedRepository<Chief>>(_ base: Base, matching text: String) {
        needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        read = { try await base.page(after: $0) }
        follow = { base.changes() }
    }

    public func matches(_ chief: Chief) -> Bool {
        needle.isEmpty || chief.name.localizedStandardContains(needle)
            || (chief.preview?.localizedStandardContains(needle) ?? false)
    }

    public func page(after cursor: String?) async throws -> Page<Chief> {
        var cursor = cursor
        for _ in 0..<Self.pagesPerRead {
            let page = try await read(cursor)
            let hits = page.items.filter(matches)
            guard hits.isEmpty, let next = page.nextCursor, next != cursor else {
                return Page(items: hits, nextCursor: page.nextCursor == cursor ? nil : page.nextCursor)
            }
            cursor = next
            try Task.checkCancellation()
        }
        return Page(items: [], nextCursor: cursor)
    }

    /// The base list's changes that concern a matching row. A row that stops matching leaves; a
    /// move is left to the next read (its neighbor may not be in this list).
    public func changes() -> AsyncStream<[ListChange<Chief>]> {
        let upstream = follow()
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                for await batch in upstream {
                    let kept = batch.compactMap { self.filtered($0) }
                    if !kept.isEmpty { continuation.yield(kept) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func filtered(_ change: ListChange<Chief>) -> ListChange<Chief>? {
        switch change {
        case let .newest(items):
            let hits = items.filter(matches)
            return hits.isEmpty ? nil : .newest(hits)
        case let .update(items):
            let hits = items.filter(matches)
            let gone = items.filter { !matches($0) }.map(\.id)
            if !gone.isEmpty, hits.isEmpty { return .remove(gone) }
            return hits.isEmpty ? nil : .update(hits)
        case .remove:
            return change
        case .move:
            return nil
        }
    }
}
