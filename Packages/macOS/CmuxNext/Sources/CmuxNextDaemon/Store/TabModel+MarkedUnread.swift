/// This client's writes of Mark as Unread (``TabModel/markedUnread``), as ``MarkedUnreadWrite`` tracks them.
extension TabModel {
    /// Shows `marked` now, before the daemon's `tab.update` answers: the
    /// round trip (hundreds of ms on a busy daemon) is never on the visible
    /// path of Mark Tab Read/Unread. The record's echo of `marked` settles it.
    @discardableResult
    public func expectMarkedUnread(_ marked: Bool) -> UInt64 {
        let seq = markWrite.expect(marked)
        publishMarkedUnread()
        return seq
    }

    /// Whether this client's write of `marked` still waits for the record's echo (``TabReads``).
    public func expectsMarkedUnread(_ marked: Bool) -> Bool { markWrite.pending == marked }

    /// Current pending `(marked, seq)` for ``TabReads``'s serialized per-tab writer.
    public var currentPendingMarkedUnread: (marked: Bool, seq: UInt64)? {
        markWrite.pending.map { ($0, markWrite.pendingSeq) }
    }

    /// Marks `seq` in flight so an unrelated `applyState` carrying the pre-toggle value cannot settle it early.
    public func beginMarkedUnreadWrite(seq: UInt64) { markWrite.begin(seq: seq) }

    /// ``TabReads``'s writer sends `marked` now, or (nil) its send ended.
    public func noteMarkedUnreadSending(_ marked: Bool?) { markWrite.noteSending(marked) }

    /// ``TabReads``'s writer for this tab ended (answered, refused, superseded or gone).
    public func endMarkedUnreadWrites() { markWrite.endWrites() }

    /// Marks `seq` answered by the daemon; settles the pending value when the record already echoes it.
    public func finishMarkedUnreadWrite(seq: UInt64) { markWrite.finish(seq: seq) }

    /// Rolls back ``expectMarkedUnread(_:)`` when the write of `marked`
    /// failed. A newer pending value (a second toggle) stays.
    public func dropExpectedMarkedUnread(_ marked: Bool, seq: UInt64? = nil) {
        guard markWrite.drop(marked, seq: seq) else { return }
        rollbacks.rolledBack("marked-unread", tab: id)
        holdKeyReads()
        publishMarkedUnread()
    }

    func publishMarkedUnread() {
        let shown = markWrite.shown
        guard markedUnread != shown else { return }
        if shown { markedUnreadGeneration &+= 1 }
        markedUnread = shown
    }
}
