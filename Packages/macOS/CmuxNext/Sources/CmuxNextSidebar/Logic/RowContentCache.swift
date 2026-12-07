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

    private struct FastKey: Hashable {
        var workspaceID: WorkspaceID
        var version: UInt64
        var machine: String?
        var asTabs: Bool
        var preferences: WorkspaceRowPreferences
        var expanded: Bool
        var now: Date
        var relative: Bool
    }

    // OSAllocatedUnfairLock: layout runs off the main actor too; a short dictionary read or write, never held across work.
    private let contents = OSAllocatedUnfairLock(initialState: [Key: WorkspaceRowContent]())
    private let fastContents = OSAllocatedUnfairLock(initialState: [FastKey: WorkspaceRowContent]())
    /// Twice a large list: a list's rows and one pass's changed rows fit; the cache starts over past it.
    static let limit = 4_096
    private let made = OSAllocatedUnfairLock(initialState: 0)

    static func == (_: RowContentCache, _: RowContentCache) -> Bool { true }
    func hash(into _: inout Hasher) {}

    /// How many contents were made, not answered from the cache (tests read it).
    var makes: Int { made.withLock { $0 } }

    /// The content for `key`, made by `make` the first time.
    func content(_ key: Key, make: () -> WorkspaceRowContent) -> WorkspaceRowContent {
        let version = key.workspace.contentVersion.value
        if version != 0 {
            let fast = FastKey(workspaceID: key.workspace.id, version: version, machine: key.machine,
                               asTabs: key.asTabs, preferences: key.preferences, expanded: key.expanded,
                               now: key.now, relative: key.relative)
            if let hit = fastContents.withLock({ $0[fast] }) { return hit }
            let content = make()
            made.withLock { $0 += 1 }
            fastContents.withLock {
                if $0.count >= Self.limit { $0.removeAll(keepingCapacity: true) }
                $0[fast] = content
            }
            return content
        }
        if let hit = contents.withLock({ $0[key] }) { return hit }
        let content = make()
        made.withLock { $0 += 1 }
        contents.withLock {
            if $0.count >= Self.limit { $0.removeAll(keepingCapacity: true) }
            $0[key] = content
        }
        return content
    }
}
