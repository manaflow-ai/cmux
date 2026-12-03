#if os(iOS)
/// The probe's trail of offset moves and layout corrections in one interval (``PagedListController``'s
/// shift detail): the first `head` entries, then how many were dropped, then the last `tail` in a
/// ring. A long update keeps both its start and its end: the trail used to stop at its first 24
/// entries, which cut off whatever moved the row after the last restore (I10-4: the last entry kept
/// was a restore, and the 1.67 pt move after it was lost). Only written while a probe asks for the
/// detail.
struct PagedListProbeTrail {
    let headCapacity: Int
    let tailCapacity: Int
    private var head: [String] = []
    private var ring: [String] = []
    /// Where the next entry overwrites the ring once it is full (its oldest entry).
    private var next = 0
    /// Entries dropped between the head and the tail.
    private(set) var dropped = 0

    init(head: Int = 16, tail: Int = 48) {
        headCapacity = max(0, head)
        tailCapacity = max(0, tail)
    }

    /// Entries noted since the trail was last cleared (kept and dropped).
    var count: Int { head.count + ring.count + dropped }

    mutating func append(_ entry: String) {
        if head.count < headCapacity {
            head.append(entry)
        } else if ring.count < tailCapacity {
            ring.append(entry)
        } else if tailCapacity > 0 {
            ring[next] = entry
            next = (next + 1) % tailCapacity
            dropped += 1
        } else {
            dropped += 1
        }
    }

    mutating func removeAll() {
        head.removeAll(keepingCapacity: true)
        ring.removeAll(keepingCapacity: true)
        next = 0
        dropped = 0
    }

    /// The kept entries in order, with a `…+N…` marker where `N` entries were dropped.
    var entries: [String] {
        var out = head
        if dropped > 0 { out.append("…+\(dropped)…") }
        out += ring[next...]
        out += ring[..<next]
        return out
    }

    /// The trail as the detail prints it.
    var joined: String { entries.joined(separator: ",") }
}
#endif
