import CmuxNextDesign
import Foundation
import os

/// Remembers each row's base content (``SidebarLayoutOptions``' `baseRowContent`): a layout pass that redraws the list for
/// one changed row no longer makes the content of every other row again. Making a row's content asks Rust for its lines
/// (an encode, a call and a decode per row); Leo's 649-machine NIGHTLY spent 13 of its 26 list-layout samples there, on
/// every relayout of the whole list (2026-11-29: "cmux is chugging rn").
///
/// The content is a pure function of the key: the row's value, its machine label and the options it reads (`now` is
/// already this minute, or the start of today). The model keeps one cache across passes; all caches compare equal, as
/// ``AgeTextCache`` does: what a cache holds never changes what a layout draws.
nonisolated final class RowContentCache: Hashable, Sendable {
    struct Key: Hashable {
        var workspace: SidebarWorkspace
        var machine: String?
        var asTabs: Bool
        var preferences: WorkspaceRowPreferences
        var expanded: Bool
        var now: Date
        var relative: Bool
    }

    /// What the cache holds. By default one generation, as before the Metal list: past `limit` it starts over. A Metal
    /// list keeps two (`keepsTwoGenerations`): `newest` holds what passes asked for since it began, `older` what they
    /// asked for before; a hit in `older` moves to `newest`, and when `newest` is full it becomes `older` and the
    /// generation before is dropped. So a list of up to `generationLimit` rows keeps every row's content across passes,
    /// and at most twice that are held. One generation cleared when full made a list longer than it miss nearly every
    /// row on every pass: at 5,000 rows each pin, fold or added row made all 5,000 contents again, 80 to 170 ms of the
    /// main thread on an M-series Mac (the sidebar list bench, `CMUX_LIST_BENCH`). The row views' list keeps today's
    /// cache untouched; that change for it is its own pull request.
    private struct Generations {
        var newest: [Key: WorkspaceRowContent] = [:]
        var older: [Key: WorkspaceRowContent] = [:]
        var two = false

        mutating func insert(_ content: WorkspaceRowContent, for key: Key) {
            if two {
                if newest.count >= RowContentCache.generationLimit {
                    older = newest
                    newest = [:]
                }
            } else if newest.count >= RowContentCache.limit {
                newest.removeAll(keepingCapacity: true)
            }
            newest[key] = content
        }
    }

    // OSAllocatedUnfairLock: layout runs off the main actor too; a short dictionary read or write, never held across work.
    private let contents = OSAllocatedUnfairLock(initialState: Generations())
    /// Twice a large list: a list's rows and one pass's changed rows fit; the cache starts over past it.
    static let limit = 4_096
    /// One generation when a Metal list keeps two: a list of this many rows (and one pass's changed rows) is kept whole.
    static let generationLimit = 8_192
    private let made = OSAllocatedUnfairLock(initialState: 0)

    /// Whether the cache keeps two generations (a Metal list draws the sidebar) or one, as before.
    var keepsTwoGenerations: Bool {
        get { contents.withLock { $0.two } }
        set {
            contents.withLock { state in
                guard state.two != newValue else { return }
                state.two = newValue
                state.older = [:]
            }
        }
    }

    static func == (_: RowContentCache, _: RowContentCache) -> Bool { true }
    func hash(into _: inout Hasher) {}

    /// How many contents were made, not answered from the cache (tests read it).
    var makes: Int { made.withLock { $0 } }
    /// How many contents are held, both generations (tests read it).
    var held: Int { contents.withLock { $0.newest.count + $0.older.count } }

    /// The content for `key`, made by `make` the first time.
    func content(_ key: Key, make: () -> WorkspaceRowContent) -> WorkspaceRowContent {
        let hit: WorkspaceRowContent? = contents.withLock { state in
            if let found = state.newest[key] { return found }
            guard state.two, let found = state.older.removeValue(forKey: key) else { return nil }
            state.insert(found, for: key)
            return found
        }
        if let hit { return hit }
        let content = make()
        made.withLock { $0 += 1 }
        contents.withLock { $0.insert(content, for: key) }
        return content
    }
}
