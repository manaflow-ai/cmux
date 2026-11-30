import Foundation
import os

/// Remembers the replies of a pure Rust rule by its request (``SidebarLayout`` folds, the list's machine marks): a
/// relayout of the whole list for one changed row no longer encodes every list's rows and machines to JSON and asks Rust
/// again. Leo's 729-machine NIGHTLY spent 63 of its 162 list-relayout samples on those two calls, most of them in
/// `JSONEncoder` (2026-11-29: "man what the fuck is happening with cmux everything is lagging to absolute fucking bits").
///
/// The rules are pure functions of their request, so a hit draws what a call would. The model keeps one cache across
/// passes; all caches compare equal, as ``RowContentCache`` does: what a cache holds never changes what a layout draws.
nonisolated final class RustReplyCache<Request: Hashable & Sendable, Reply: Sendable>: Hashable, Sendable {
    // OSAllocatedUnfairLock: layout runs off the main actor too; a short dictionary read or write, never held across a call.
    private let replies = OSAllocatedUnfairLock(initialState: [Request: Reply]())
    private let asked = OSAllocatedUnfairLock(initialState: 0)
    private let consulted = OSAllocatedUnfairLock(initialState: 0)
    /// Past this many requests the cache starts over: a list's folds and one pass's changed lists fit.
    let limit = 1_024

    static func == (_: RustReplyCache, _: RustReplyCache) -> Bool { true }
    func hash(into _: inout Hasher) {}

    /// How many requests went to Rust, not answered from the cache (tests read it).
    var calls: Int { asked.withLock { $0 } }
    /// How many requests were looked up at all, hit or miss: each one built and hashed its whole request (benches read it).
    var asks: Int { consulted.withLock { $0 } }

    /// The reply to `request`, from `call` the first time; a nil reply (Rust refused) is not kept.
    func reply(_ request: Request, call: () -> Reply?) -> Reply? {
        consulted.withLock { $0 += 1 }
        if let hit = replies.withLock({ $0[request] }) { return hit }
        asked.withLock { $0 += 1 }
        guard let reply = call() else { return nil }
        replies.withLock {
            if $0.count >= limit { $0.removeAll(keepingCapacity: true) }
            $0[request] = reply
        }
        return reply
    }
}
