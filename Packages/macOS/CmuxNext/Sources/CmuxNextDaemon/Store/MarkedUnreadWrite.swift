/// A tab's Mark as Unread as the daemon's record says it, and this client's writes of it that the record has not
/// echoed yet (``TabModel/markedUnread``). ``TabReads`` sends the writes one at a time per tab; each write has a
/// sequence number, so rapid toggles never let an older answer or an unrelated record clobber a newer toggle.
struct MarkedUnreadWrite {
    /// The mark as the daemon's tab record says it.
    private(set) var record = false
    /// A mark or clear this client sent that the record has not echoed yet.
    private(set) var pending: Bool?
    private(set) var pendingSeq: UInt64 = 0
    private var lastSeq: UInt64 = 0
    /// True while ``TabReads`` drives `pending` to the daemon.
    private var inFlight = false
    /// The value ``TabReads``'s writer sends now (nil between sends).
    private var sending: Bool?

    /// What the tab shows: this client's write first, else the record.
    var shown: Bool { pending ?? record }

    mutating func expect(_ marked: Bool) -> UInt64 {
        lastSeq &+= 1
        pending = marked
        pendingSeq = lastSeq
        return lastSeq
    }

    mutating func begin(seq: UInt64) { if pendingSeq == seq { inFlight = true } }

    mutating func noteSending(_ marked: Bool?) { sending = marked }

    mutating func finish(seq: UInt64) {
        guard pendingSeq == seq else { return }
        inFlight = false
        sending = nil
        if pending == record { pending = nil }
    }

    /// Drops the pending `marked` (of `seq`, when given); false when a newer write replaced it.
    mutating func drop(_ marked: Bool, seq: UInt64?) -> Bool {
        guard pending == marked, seq == nil || pendingSeq == seq else { return false }
        settle()
        return true
    }

    /// Takes the record's mark; true when it changed. While a write is in flight, an unchanged record still carries
    /// the pre-toggle value and settles nothing. A record that changes to the pending value settles it, unless the
    /// write being sent carries the other value (that older write lands after, and the newer pending value must still
    /// be sent). Otherwise a daemon that never answers the write keeps the pending value forever and hides every later
    /// mark of the record.
    mutating func apply(record marked: Bool) -> Bool {
        let changed = record != marked
        record = marked
        if pending == marked, !inFlight { settle() }
        // In flight, the record's value shows, but the write in flight and its `sending` stay: it can still land.
        else if pending == marked, changed, sending == nil || sending == marked { pending = nil }
        return changed
    }

    /// ``TabReads``'s writer for this tab ended: nothing is in flight any more.
    mutating func endWrites() {
        inFlight = false
        sending = nil
    }

    private mutating func settle() {
        pending = nil
        inFlight = false
        sending = nil
    }
}
