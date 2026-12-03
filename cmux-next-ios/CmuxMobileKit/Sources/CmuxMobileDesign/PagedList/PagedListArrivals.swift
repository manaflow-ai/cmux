/// The rows counted on the newest-rows indicator since the reader left the newest end: each row
/// once, however often it comes back to the top (a conversation that posts again re-sorts there
/// each time; Home counted "256 new" for 25 conversations, lib request I9-3). Plain values, so the
/// rule is tested without UIKit.
///
/// Bounded: past ``dedupeCap`` distinct rows it stops remembering ids and counts every arrival, so
/// a reader away for hours under a flood does not grow it without end (the count is past what any
/// indicator shows by then).
struct PagedListArrivals<ID: Hashable> {
    /// Rows counted.
    private(set) var count = 0
    /// The rows counted, while under the cap.
    private(set) var ids: Set<ID> = []
    /// Arrivals counted past the cap (not deduplicated).
    private(set) var overflow = 0

    static var dedupeCap: Int { 10_000 }

    var isEmpty: Bool { count == 0 }

    /// Counts `arrived` (rows now at the newest end); returns how many were not counted before.
    @discardableResult
    mutating func add(_ arrived: some Sequence<ID>) -> Int {
        var added = 0
        for id in arrived {
            if ids.count < Self.dedupeCap {
                guard ids.insert(id).inserted else { continue }
            } else {
                guard !ids.contains(id) else { continue }
                overflow += 1
            }
            added += 1
        }
        count += added
        return added
    }

    /// Takes in another count (rows held under a resting finger, counted when a drag starts):
    /// returns how many were not counted here before.
    @discardableResult
    mutating func add(_ other: PagedListArrivals<ID>) -> Int {
        let added = add(other.ids)
        overflow += other.overflow
        count += other.overflow
        return added + other.overflow
    }

    /// The reader is back at the newest end: the next time they leave, every row counts afresh.
    mutating func reset() {
        count = 0
        overflow = 0
        ids.removeAll()
    }
}
