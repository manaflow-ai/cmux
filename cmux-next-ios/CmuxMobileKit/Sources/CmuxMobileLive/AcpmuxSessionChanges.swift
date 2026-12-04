import Foundation

/// Which chat each change of ``AcpmuxHub/sessions`` was about, newest last and bounded, so a list
/// that shows the hub's chats patches only the rows told changed since it last looked (O(changed))
/// instead of reading every row it shows again (the Cloud chats list's re-read on every
/// `listRevision`, gap audit B X5-1). A notice names its one chat; a page or a whole list landing
/// names none, and a reader asked about it reads every row it shows.
struct AcpmuxSessionChanges {
    /// Changes kept: past it the oldest go, and a reader that far behind reads every row it shows.
    static let capacity = 1024

    private struct Entry {
        let revision: Int
        /// Nil: every chat may have changed (a page or a whole list).
        let id: String?
    }

    private var entries: [Entry] = []
    /// The oldest revision `entries` still answers for (a change at or before it may have been dropped).
    private var floor = 0

    /// `revision` was a change of chat `id` (nil: of any chat).
    mutating func note(_ revision: Int, _ id: String?) {
        entries.append(Entry(revision: revision, id: id))
        guard entries.count > Self.capacity else { return }
        let drop = entries.count - Self.capacity
        floor = entries[drop - 1].revision
        entries.removeFirst(drop)
    }

    /// The chats changed after `revision`, up to now; nil when that can't be said (a page or a whole
    /// list landed after it, or it is older than what is kept).
    func since(_ revision: Int) -> Set<String>? {
        guard revision >= floor else { return nil }
        var ids: Set<String> = []
        for entry in entries.reversed() {
            guard entry.revision > revision else { break }
            guard let id = entry.id else { return nil }
            ids.insert(id)
        }
        return ids
    }
}
