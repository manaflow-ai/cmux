import Foundation

/// How many chats the phone keeps loaded in the background: the ``limit`` most recently used,
/// plus the pinned ones and the ones on screen. Every other chat keeps its list row and loads
/// when it is opened (Leo, 2026-12-01: "there may well be hundreds of chats. we need to cap a
/// few dozen based off recency").
///
/// A kept chat holds an `AgentChatStore` and its live source, and each live source attaches
/// again on every link up, so without a cap a phone that had touched hundreds of chats (grid
/// cards, Feed replies, Home) held and re-read every one of them for the whole launch.
///
/// Recency is use on this phone: a chat opened, drawn as a card or answered from the Feed is
/// used. A counter, not a clock, so two uses in one frame still have an order.
public struct RecentChatCap: Sendable {
    /// A few dozen (Leo's words): more than a screen of grid cards and the chats a person moves
    /// between, few enough that a link up re-reads a bounded set.
    public static let defaultLimit = 32

    public let limit: Int
    private var tick: UInt64 = 0
    private var lastUsed: [String: UInt64] = [:]

    public init(limit: Int = Self.defaultLimit) {
        self.limit = max(1, limit)
    }

    /// `key` was used now.
    public mutating func touch(_ key: String) {
        tick &+= 1
        lastUsed[key] = tick
    }

    /// `key` is no longer kept (dropped, or invalidated).
    public mutating func forget(_ key: String) {
        lastUsed.removeValue(forKey: key)
    }

    public mutating func forgetAll() {
        lastUsed.removeAll()
    }

    /// The keys to let go so that at most ``limit`` evictable keys stay: the least recently used
    /// first. `kept` are the keys held now; `exempt` (pinned, on screen, holding something the
    /// person typed) never go and do not count against the limit.
    public func evictions(kept: some Collection<String>, exempt: (String) -> Bool) -> [String] {
        let evictable = kept.filter { !exempt($0) }
        guard evictable.count > limit else { return [] }
        return evictable
            .sorted { (lastUsed[$0] ?? 0, $0) < (lastUsed[$1] ?? 0, $1) }
            .prefix(evictable.count - limit)
            .map { $0 }
    }
}
