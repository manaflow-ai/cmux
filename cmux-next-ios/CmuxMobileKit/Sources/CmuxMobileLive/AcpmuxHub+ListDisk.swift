import CmuxConnectivityTelemetry
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The chat list across a relaunch (Aziz, 2026-12-11: "disk copy across relaunches").
///
/// A hub follows its list across reconnects (`AcpmuxHub+ListFollow.swift`), but the rows and the
/// position lived in memory: every launch of the app read the Mac's whole list again. Now the
/// hub keeps both in ``AcpmuxListDisk`` whenever it takes a position (a list read to its end, a
/// follow applied) and when the app goes to the background, and a new run starts from them: its
/// first watch is a follow from the kept position, under the kept holder name.
///
/// Nothing new is asked of the Mac, and nothing is trusted that a reconnect did not already
/// trust. The Mac's phone host hands acpmux the cursor only while it remembers this holder and
/// the phone may see what it saw then (cmux-mobile-host `acpmux_list_follow.rs`); acpmux follows
/// only a position of its own run that its log still reaches. Otherwise the Mac answers its
/// list, and the phone reads it as a first connect does, once.
///
/// The kept rows are not shown before the Mac answers: one may be of a chat deleted since,
/// hidden from phones since, or no longer waiting on the person, and the Feed and the workspace
/// rows read the hub as the Mac's word. They come in together with the follow that makes them
/// current, in one write; a Mac that answers its list instead lets them go unread.
///
/// A list read that begins takes the copy away at once (the holder names the new list to the
/// Mac from that moment), so a run killed in the middle of one leaves no copy, and the next
/// launch reads the list.
extension AcpmuxHub {
    /// What ``keepList(in:account:mac:)`` set: where the list is kept and whose it is.
    struct ListKeeper {
        var disk: AcpmuxListDisk
        var account: String
        var mac: String
    }

    /// Keeps this hub's chat list in `disk` for `account`'s `mac`, and starts from the copy kept
    /// there: read off the main thread now, taken by the first bind (which waits for the read).
    /// Call it before the hub's first bind.
    public func keepList(in disk: AcpmuxListDisk, account: String, mac: String) {
        guard !account.isEmpty, !mac.isEmpty else { return }
        listKeeper = ListKeeper(disk: disk, account: account, mac: mac)
        // A hub that already holds a position has a list of this run: nothing on disk is newer.
        guard listCursor == nil, sessions.isEmpty, connection == nil else { return }
        listRestoring = Task { [weak self] in
            let entry = await Task.detached(priority: .userInitiated) { disk.load(account: account, mac: mac) }.value
            guard let self else { return }
            self.listRestoring = nil
            guard let entry, self.listKeeper?.account == account, self.listKeeper?.mac == mac,
                  self.listCursor == nil, self.sessions.isEmpty, self.connection == nil else { return }
            self.restoringList = true
            self.listHolder = entry.holder
            self.listCursor = AcpmuxListCursor(epoch: entry.epoch, seq: entry.seq)
            self.restoringList = false
            self.followKeeps = (entry.whole, [])
            self.restoredRows = entry.rows
            log.info("acpmux list kept on disk: \(entry.rows.count, privacy: .public) rows at \(Int(entry.seq), privacy: .public)")
        }
    }

    /// The kept rows join `sessions` (the Mac answered a follow from their position), under any
    /// row a notice already told on this connection.
    func takeRestoredRows() {
        guard let rows = restoredRows else { return }
        restoredRows = nil
        var next = sessions
        for row in rows where next[row.id] == nil && !purgedSinceWatch.contains(row.id) { next[row.id] = row }
        if next != sessions { sessions = next }
        ConnectivityTelemetry.shared.record(.hub, "list_from_disk", outcome: .success, fields: ["rows": .number(Double(rows.count))])
    }

    /// The position held changed (``listCursor``'s `didSet`): a new one is kept with the rows held
    /// now; none (a list read began, the Mac no longer follows) takes the copy away.
    func listCursorChanged(from old: AcpmuxListCursor?) {
        guard !restoringList, let keeper = listKeeper, listCursor != old else { return }
        if listCursor == nil {
            keeper.disk.forget(account: keeper.account, mac: keeper.mac)
        } else {
            saveList(now: false)
        }
    }

    /// Writes the list held now (the app goes to the background): the next launch's follow then
    /// brings only what changed after.
    public func saveList() { saveList(now: true) }

    private func saveList(now: Bool) {
        // Kept rows not yet taken are the copy on disk already.
        guard let keeper = listKeeper, let cursor = listCursor, restoredRows == nil else { return }
        keeper.disk.save(AcpmuxListDisk.Entry(
            version: AcpmuxListDisk.formatVersion, account: keeper.account, mac: keeper.mac, holder: listHolder,
            epoch: cursor.epoch, seq: cursor.seq, whole: listWhole, savedAt: Date(), rows: Array(sessions.values)), now: now)
    }

    /// The newest `limit` chats a chat list shows, as the hub holds them, when its list is current.
    /// Nil while it is not: no connection, a list read under way (rows an earlier connection left
    /// are still among them), rows from disk the Mac has not answered over, or a notice dropped
    /// since the watch began. `complete`: the hub holds every chat of the Mac.
    ///
    /// This is what a Chats list starts from (`LiveAgentChats.swift`): the page has no rows of its
    /// own from before this connection, so it cannot show one the hub has since learned is gone,
    /// renamed or new.
    func heldChats(limit: Int) -> (rows: [AcpmuxSession], complete: Bool)? {
        guard isReady, connection != nil, !readingRest, restoredRows == nil, !droppedSinceWatch else { return nil }
        let listed = Self.seedOrder(sessions.values.filter(\.listed))
        return (Array(listed.prefix(limit)), listWhole)
    }

    /// Stops keeping the list (sign-out): nothing is written after it.
    public func stopKeepingList() {
        listKeeper = nil
        listRestoring?.cancel()
        listRestoring = nil
        restoredRows = nil
    }
}
