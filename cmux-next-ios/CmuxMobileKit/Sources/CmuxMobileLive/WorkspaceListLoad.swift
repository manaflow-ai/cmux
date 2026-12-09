import Foundation
import CmuxMobileModel

/// The phone's side of `workspace-list-sync-v1` (cmux-tui `workspace_delta.rs`): the Mac's list
/// held as rows by id, the Mac's sidebar order, and the cursor of the last change set applied.
///
/// Every reply of that protocol carries `sidebar_order` (every workspace's id, in the order the
/// Mac's sidebar shows them) and its cursor (`epoch`, `seq`). A `since` reply carries the rows that
/// changed past the cursor sent (`changed`; `stale`, those that did not fit, to read by id;
/// `removed`), or `too_old`. An `ids` reply carries the rows asked for (`rows`; `rest`, those that
/// did not fit; `closed`, those the Mac no longer has). No reply is the whole tree, and none is
/// more than 64 KiB of rows.
///
/// What it guarantees the person (Aziz, 2026-12-07: "never a gap, a placeholder row, or incorrect
/// data"): ``prefixSnapshot()`` is the Mac's rows from the top of its order up to the first one
/// not held, each row whole, in the Mac's newest order. Nothing past that row, so no gap; no
/// row stands for one not read. ``snapshot()`` is the whole list, only once every row of the
/// newest order is held as the Mac has it now and a `since` after the last row read found nothing
/// left to read.
///
/// A row the Mac changed past what a `since` reply could carry (`stale`) stays held, as the Mac
/// showed it at its `seq`, until it is read again, after every row not held at all (2026-12-08
/// bench at 20 changes a second: dropping it emptied a warm list's top for 20 s on a relay, and a
/// row renamed three times during a cold read was read three times; held, it is read once, at the
/// end). The top shown is never shorter for it, and the whole list waits for it.
///
/// The newest word wins: each row keeps the `seq` it was read at, and a reply read before it (a
/// reply of a request sent earlier, with two or three out at once) does not replace it; the order
/// and the tree's identity come from the reply with the highest `seq`.
public struct WorkspaceListLoad: @unchecked Sendable {
    // Unchecked: the rows are Foundation JSON values (immutable dictionaries and arrays), copied
    // with the value, never mutated in place.

    struct Cursor: Sendable, Equatable {
        var epoch: String
        var seq: Int
    }

    /// What one reply came to.
    enum Outcome: Equatable {
        /// Applied.
        case applied
        /// The cursor sent is older than the Mac's ring (or from another run of its daemon): no
        /// held row can be trusted, so all are dropped and read again.
        case tooOld
        /// A whole tree: the Mac's daemon does not serve `workspace-list-sync-v1` (an older one,
        /// or a view of the list it prunes), so the reply is the list.
        case whole
    }

    struct Malformed: Error {}

    /// The ids a request for rows names at most; the Mac's 64 KiB bound ends most replies first.
    static let batchIDs = 256

    /// The `since` chain's cursor: every change past it is still to be read. Nil until a `since`
    /// reply (or a `too_old`) gave one.
    private(set) var cursor: Cursor?
    /// The Mac's sidebar order, from the newest reply.
    private(set) var order: [Int] = []
    private var orderSeq = -1
    private var rows: [Int: (seq: Int, row: [String: Any])] = [:]
    /// The tree's identity, revisions and groups, from the newest reply.
    private var header: [String: Any] = [:]
    private var epoch: String?
    /// Ids a request is out for.
    private(set) var asked: Set<Int> = []
    /// Held rows the Mac changed past their `seq`, at the `seq` a `since` said so: read again before
    /// the list is whole, after the rows not held at all.
    private var stale: [Int: Int] = [:]
    /// Ids this read asked for (since ``markClean()``): each row is read at most once a read, so a
    /// read under churn ends. A row the Mac changed after this read took it stays held, and stale,
    /// for the next read (the refresh right after a bind), never chased within this one: under 20
    /// changes a second a cold relay read re-read renamed rows for 139 s and 13.4 MB, against the
    /// paged read's 44 s and 4.3 MB (the bench, 2026-12-08).
    private var readThisRead: Set<Int> = []
    /// This read stopped chasing (``WorkspaceSync/syncChaseRounds``): a rows reply's newer order is
    /// not taken, so the order the read ends on is the last `since`'s and no new id joins it.
    var orderFrozen = false
    /// Ids the Mac said it no longer has, at the `seq` it said so: an order read before that does
    /// not bring them back.
    private var closed: [Int: Int] = [:]
    /// A `since` was applied after the last row read and with every row of the order held: the
    /// held list is the Mac's as of that reply.
    private(set) var settled = false
    /// A reply changed what is held since ``markClean()`` (a row, the order, a close, the groups, a
    /// new run of the daemon): a read that leaves it clean found nothing new. A flag, not a count: a
    /// new epoch starts the load over, and a count started over could match the one before.
    private(set) var dirty = false
    /// What the rows read so far cost on the wire, to size the next request (``batchLimit``).
    private var rowBytes = 0
    private var rowsRead = 0

    /// Starts a read: nothing it finds is new yet.
    mutating func markClean() {
        dirty = false
        readThisRead = []
        orderFrozen = false
    }

    /// The load to start the next read from when this one stopped midway (the link dropped): the
    /// rows held and the cursor, nothing asked. Its next `since` brings what changed past the
    /// cursor, so no row it holds is read again unless it changed.
    var resumable: WorkspaceListLoad {
        var load = self
        load.asked = []
        load.settled = false
        load.endRead()
        return load
    }

    /// The read's own marks go with it (what it read, its frozen order): a held load's stale rows are
    /// the next read's to read.
    mutating func endRead() {
        readThisRead = []
        orderFrozen = false
    }

    /// Ids of the order still to read this read and not out: rows never held, and stale rows this
    /// read did not read yet. A `since` that makes it grow brought the read more to chase.
    var toRead: Int {
        order.reduce(0) { count, id in
            count + (((rows[id] == nil || (stale[id] != nil && !readThisRead.contains(id))) && !asked.contains(id)) ? 1 : 0)
        }
    }

    /// Ids one request names: about one reply's worth of rows (64 KiB at the rows' average size so
    /// far), so a window of requests reads the top of the list first, not past it.
    var batchLimit: Int {
        guard rowsRead > 0 else { return 32 }
        return min(max(65_536 / max(rowBytes / rowsRead, 1), 8), Self.batchIDs)
    }

    /// A rows reply of `bytes` carried `count` rows.
    mutating func noteRows(_ count: Int, bytes: Int) {
        guard count > 0 else { return }
        rowsRead += count
        rowBytes += bytes
    }

    init() {}

    /// A whole list a paged read took (`WholeListPages`), held at the cursor its first page carried
    /// (the daemon reads it before that page's rows, so a `since` from it names every change made
    /// during and after the pages). Nil when the pages carry no cursor (an older daemon).
    init?(paged reply: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return nil }
        let data = object["data"] as? [String: Any] ?? object
        guard let epoch = data["epoch"] as? String, let seq = (data["seq"] as? NSNumber)?.intValue,
              let workspaces = data["workspaces"] as? [[String: Any]] else { return nil }
        self.epoch = epoch
        cursor = Cursor(epoch: epoch, seq: seq)
        orderSeq = seq
        var header = data
        for key in Self.replyOnlyKeys { header.removeValue(forKey: key) }
        self.header = header
        for row in workspaces {
            guard let id = (row["id"] as? NSNumber)?.intValue, rows[id] == nil else { continue }
            order.append(id)
            rows[id] = (seq, row)
        }
        settled = true
        dirty = true
    }

    /// Every row of the order is held and none is out or left to read this read: the list to end
    /// on once a read stops chasing the Mac's changes (``WorkspaceSync/syncChaseRounds``).
    var wholeHeld: Bool { cursor != nil && asked.isEmpty && !hasStaleToRead && prefixCount == order.count }

    /// The rows held, by id (tests).
    var heldIDs: Set<Int> { Set(rows.keys) }

    /// How many rows of the order, from its top, are held.
    var prefixCount: Int {
        var count = 0
        for id in order {
            guard rows[id] != nil else { break }
            count += 1
        }
        return count
    }

    /// Every row of the order is held as the Mac has it, and a `since` after the last row read found
    /// nothing more.
    /// A row of the order this read already took and the Mac changed since stays stale and does not
    /// hold the read up (``readThisRead``).
    var isComplete: Bool { settled && cursor != nil && !hasStaleToRead && prefixCount == order.count }

    /// A row of the order is held stale and this read has not read it yet (a stale id out of the
    /// order never holds the read up).
    private var hasStaleToRead: Bool {
        !stale.isEmpty && order.contains { stale[$0] != nil && !readThisRead.contains($0) }
    }

    /// A row of the order is held stale: the next read reads it again.
    var holdsStale: Bool { !stale.isEmpty && order.contains { stale[$0] != nil } }

    /// Held rows still to be read again (tests).
    var staleIDs: Set<Int> { Set(stale.keys) }

    // MARK: Requests

    /// The `list-workspaces` params of a `since` from the held cursor (none held: an empty one,
    /// which the Mac answers `too_old` with its order and its cursor).
    var sinceParams: [String: Any] {
        ["since": ["epoch": cursor?.epoch ?? "", "seq": cursor?.seq ?? 0, "whole": false] as [String: Any]]
    }

    /// The `list-workspaces` params of a read of `ids`.
    func rowsParams(_ ids: [Int]) -> [String: Any] {
        ["since": ["epoch": cursor?.epoch ?? epoch ?? "", "seq": cursor?.seq ?? 0, "whole": false, "ids": ids] as [String: Any]]
    }

    /// The next ids to read: the first rows of the order not held and not asked for, in the
    /// order's order, so the rows nearest the top (the ones the person sees next) come first; once
    /// every row is held or asked, the stale ones, in the same order. Marks them asked.
    mutating func nextBatch(limit: Int? = nil) -> [Int] {
        let limit = limit ?? batchLimit
        var batch: [Int] = []
        for id in order where rows[id] == nil && !asked.contains(id) {
            batch.append(id)
            if batch.count == limit { break }
        }
        if batch.isEmpty, !stale.isEmpty {
            for id in order where stale[id] != nil && !asked.contains(id) && !readThisRead.contains(id) {
                batch.append(id)
                if batch.count == limit { break }
            }
        }
        asked.formUnion(batch)
        readThisRead.formUnion(batch)
        return batch
    }

    /// A read of `ids` failed or went: they are not asked for any more.
    mutating func release(_ ids: [Int]) {
        asked.subtract(ids)
        readThisRead.subtract(ids)
    }

    /// Rows are still to be read (not held and not asked for).
    var hasUnasked: Bool {
        order.contains { (rows[$0] == nil || (stale[$0] != nil && !readThisRead.contains($0))) && !asked.contains($0) }
    }

    // MARK: Replies

    /// Applies one reply (`ids`: what its request asked for, nil for a `since`).
    @discardableResult
    mutating func apply(_ reply: Data, asked ids: [Int]? = nil) throws -> Outcome {
        // Answered: no longer out, and still read this read (``release`` is for a read that failed).
        if let ids { asked.subtract(ids) }
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { throw Malformed() }
        if object["ok"] as? Bool == false {
            let error = object["error"] as? [String: Any]
            throw DaemonReplyError(message: error?["message"] as? String ?? object["error"] as? String ?? "list-workspaces failed",
                                   code: error?["code"] as? String ?? object["error_code"] as? String)
        }
        let data = object["data"] as? [String: Any] ?? object
        guard let order = Self.ints(data["sidebar_order"]), let epoch = data["epoch"] as? String,
              let seq = (data["seq"] as? NSNumber)?.intValue else {
            guard data["workspaces"] is [Any] else { throw Malformed() }
            return .whole
        }
        if epoch != self.epoch {
            // Another run of the Mac's daemon: its ids and seqs are not this one's.
            self = WorkspaceListLoad()
            self.epoch = epoch
            dirty = true
        }
        // A rows reply's order only when it is newer: one at the same seq may be the order the Mac
        // kept with an earlier read, older than a `since` at that seq (re-review of 60febcee: the
        // top would flicker back once).
        if (seq > orderSeq && !(orderFrozen && ids != nil)) || (ids == nil && seq == orderSeq) {
            orderSeq = seq
            let order = order.filter { id in closed[id].map { $0 < seq } ?? true }
            if order != self.order { dirty = true }
            self.order = order
            // A stale row that left the order (closed, or hidden as incognito, which names it in
            // no `removed`) is not read again: it goes, row and mark, and a read that brings it
            // back reads it whole.
            if !stale.isEmpty {
                let kept = Set(order)
                for id in stale.keys where !kept.contains(id) {
                    stale[id] = nil
                    rows[id] = nil
                }
            }
            var header = data
            for key in Self.replyOnlyKeys { header.removeValue(forKey: key) }
            // A group renamed, collapsed or recoloured changes no row: the groups say so.
            if !NSArray(array: self.header["groups"] as? [Any] ?? []).isEqual(to: header["groups"] as? [Any] ?? []) {
                dirty = true
            }
            self.header = header
        }
        if data["too_old"] as? Bool == true {
            // Nothing held can be trusted from here: every row is read again past this cursor.
            rows = [:]
            stale = [:]
            dirty = true
            cursor = Cursor(epoch: epoch, seq: seq)
            settled = false
            // The order's first rows come with it: the first screen after one round trip.
            for case let row as [String: Any] in data["rows"] as? [Any] ?? [] { hold(row, at: seq) }
            return .tooOld
        }
        if ids != nil {
            // Read before the cursor's `since`: a change between its read and the cursor is in no
            // `since` still to come, so the row is read again (replies come in the order the Mac
            // answered them, but a task group may hand them over out of it).
            if let rest = Self.ints(data["rest"]), let cursor, seq < cursor.seq { readThisRead.subtract(rest) }
            if let cursor, seq < cursor.seq {
                // Its rows may miss a change the cursor's `since` named before them: each is held
                // stale at the cursor (drawn, read again by the next read), never asked again in this
                // one. Dropping them asked them again each time a `since` passed the rows in flight,
                // and a read under churn never ended (kit 48171807755: 4,096 replies, then Malformed).
                for case let row as [String: Any] in data["rows"] as? [Any] ?? [] {
                    guard let id = (row["id"] as? NSNumber)?.intValue, rows[id] == nil else { continue }
                    if let gone = closed[id], gone >= seq { continue }
                    rows[id] = (seq, row)
                    stale[id] = max(stale[id] ?? cursor.seq, cursor.seq)
                    dirty = true
                }
                settled = false
                return .applied
            }
            // Ids past what the reply carried (`rest`) were not read: asked again in this read.
            if let rest = Self.ints(data["rest"]) { readThisRead.subtract(rest) }
            let read = data["rows"] as? [Any] ?? []
            noteRows(read.count, bytes: reply.count)
            for case let row as [String: Any] in read { hold(row, at: seq) }
            for id in Self.ints(data["closed"]) ?? [] { close(id, at: seq) }
            settled = false
            return .applied
        }
        for case let row as [String: Any] in data["changed"] as? [Any] ?? [] { hold(row, at: seq) }
        for id in Self.ints(data["removed"]) ?? [] { close(id, at: seq) }
        // Changed past what the reply could carry: read again by id, unless read since. The row
        // held stays drawn until then.
        for id in Self.ints(data["stale"]) ?? [] where (rows[id]?.seq ?? Int.max) < seq {
            stale[id] = max(stale[id] ?? seq, seq)
        }
        if cursor.map({ seq >= $0.seq }) ?? true { cursor = Cursor(epoch: epoch, seq: seq) }
        settled = asked.isEmpty && !hasStaleToRead && prefixCount == self.order.count
        return .applied
    }

    private mutating func hold(_ row: [String: Any], at seq: Int) {
        guard let id = (row["id"] as? NSNumber)?.intValue else { return }
        if let held = rows[id], held.seq > seq { return }
        if let gone = closed[id], gone >= seq { return }
        rows[id] = (seq, row)
        if let mark = stale[id], mark <= seq { stale[id] = nil }
        dirty = true
    }

    private mutating func close(_ id: Int, at seq: Int) {
        if let held = rows[id], held.seq > seq { return }
        // The order stays the Mac's: the reply that says so carries an order without it, and a
        // later one never brings it back.
        if rows.removeValue(forKey: id) != nil { dirty = true }
        stale[id] = nil
        closed[id] = max(closed[id] ?? seq, seq)
        // A frozen order takes no newer one, so the close leaves it here (else it stays a hole).
        if orderFrozen, let index = order.firstIndex(of: id) {
            order.remove(at: index)
            dirty = true
        }
    }

    // MARK: Kept across launches

    /// The load as a JSON object to keep on disk (``HeldLists``) for `macID`: what a relaunch needs
    /// to ask the Mac only for what changed past the cursor. Only the rows of the Mac's order (a
    /// workspace that left it, closed or turned incognito, is not written), and no close marks (they
    /// matter only against replies of this run), and no stale row (it is read again). Nil before a
    /// cursor.
    func encoded(macID: String) -> Data? {
        guard let cursor, let epoch else { return nil }
        let object: [String: Any] = [
            "version": 2, "mac_id": macID, "epoch": epoch, "cursor_epoch": cursor.epoch, "cursor_seq": cursor.seq,
            "order": order, "order_seq": orderSeq, "header": header, "settled": settled,
            "rows": order.compactMap { id in
                stale[id] == nil ? rows[id].map { ["seq": $0.seq, "row": $0.row] as [String: Any] } : nil
            },
        ]
        return try? JSONSerialization.data(withJSONObject: object)
    }

    /// A load ``encoded(macID:)`` kept for `macID`; nil for anything else (another Mac's file,
    /// another format).
    init?(encoded data: Data, macID: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["version"] as? Int == 2, object["mac_id"] as? String == macID, let epoch = object["epoch"] as? String,
              let cursorEpoch = object["cursor_epoch"] as? String, let cursorSeq = object["cursor_seq"] as? Int,
              let order = Self.ints(object["order"]), let orderSeq = object["order_seq"] as? Int,
              let header = object["header"] as? [String: Any], let rows = object["rows"] as? [[String: Any]] else { return nil }
        self.epoch = epoch
        cursor = Cursor(epoch: cursorEpoch, seq: cursorSeq)
        self.order = order
        self.orderSeq = orderSeq
        self.header = header
        settled = object["settled"] as? Bool ?? false
        for entry in rows {
            guard let seq = entry["seq"] as? Int, let row = entry["row"] as? [String: Any],
                  let id = (row["id"] as? NSNumber)?.intValue else { continue }
            self.rows[id] = (seq, row)
        }
    }

    /// Lets go of what a whole list no longer needs: the rows of workspaces out of the Mac's order
    /// (closed, or hidden as incognito), and close marks at or before the cursor (no reply still
    /// to come is older). A long session then holds the Mac's list, not every row it ever saw.
    mutating func compact() {
        guard isComplete, let cursor else { return }
        let kept = Set(order)
        rows = rows.filter { kept.contains($0.key) }
        stale = stale.filter { kept.contains($0.key) }
        closed = closed.filter { $0.value > cursor.seq }
    }

    /// The rows held, including any out of the order (tests).
    var rowCount: Int { rows.count }

    // MARK: Snapshots

    /// The rows of the order's top that are held, as a `list-workspaces` reply's data (the
    /// tree's identity and groups, `workspaces` in the Mac's order), without `tree_revision`: a
    /// part of the tree is not a tree to hold.
    func prefixSnapshot() throws -> Data {
        var data = header
        data.removeValue(forKey: "tree_revision")
        data["workspaces"] = order.prefix(prefixCount).compactMap { rows[$0]?.row }
        return try JSONSerialization.data(withJSONObject: data)
    }

    /// The whole list (``isComplete``), with the `tree_revision` of the newest reply, which the
    /// next list sends back as `known`.
    func snapshot() throws -> Data {
        guard isComplete || wholeHeld else { throw Malformed() }
        var data = header
        data["workspaces"] = order.compactMap { rows[$0]?.row }
        return try JSONSerialization.data(withJSONObject: data)
    }

    /// The fields of a reply that describe the reply, not the tree.
    static let replyOnlyKeys = [
        "rows", "rest", "closed", "changed", "stale", "removed", "delta", "too_old", "sidebar_order", "epoch", "seq",
        "workspaces", "lines_written_before_read", "order",
    ]

    private static func ints(_ value: Any?) -> [Int]? {
        (value as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
    }
}

extension WorkspaceSync {
    /// The daemon's capability for `workspace-list-sync-v1`.
    nonisolated static let syncCapability = "workspace-list-sync-v1"
    /// How many requests a list read keeps out at once (`syncList`), sized by what the link
    /// carries: from 2, one more each reply while the throughput rises and twice the
    /// bandwidth-delay product (the shortest round trip seen times the throughput so far, in
    /// replies of the average size) asks for more; never past ``cap`` (about 384 KiB of rows), so a
    /// terminal's keystrokes, a chat's replies and the agents' reads on the same link never queue
    /// behind more than that. The Mac answers a line's requests in order: a second and a third keep
    /// the link busy across the round trip.
    struct SyncWindow: Sendable {
        static let start = 2
        static let cap = 6
        private(set) var limit = SyncWindow.start
        private var shortest = Double.infinity
        private var bytes = 0.0
        private var replies = 0.0
        private var lastRate = 0.0
        private let started: ContinuousClock.Instant

        init(started: ContinuousClock.Instant) {
            self.started = started
        }

        /// A reply of `bytes` sent at `sent` came at `now`.
        mutating func reply(bytes count: Int, sent: ContinuousClock.Instant, now: ContinuousClock.Instant) {
            shortest = min(shortest, Self.seconds(now - sent))
            bytes += Double(count)
            replies += 1
            let elapsed = Self.seconds(now - started)
            guard elapsed > 0, replies > 0 else { return }
            let rate = bytes / elapsed
            let average = bytes / replies
            let wanted = min(max(Int((2 * shortest * rate / average).rounded(.up)), Self.start), Self.cap)
            if wanted > limit, rate > lastRate * 1.05 {
                limit += 1
            } else if wanted < limit {
                limit = wanted
            }
            lastRate = rate
        }

        private static func seconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
    }
    /// A `since` goes out after this many row replies while rows are still read, so the rows held
    /// follow the Mac's changes during a long read, not only at its end.
    nonisolated static let syncSinceEvery = 6
    /// How often the held top of a list being read is shown again, at most.
    nonisolated static let syncShowEvery = Duration.milliseconds(100)
    /// A runaway bound on one list's replies.
    nonisolated static let syncMaxReplies = 4096
    /// A read's last-word `since`s that may still bring rows to read (rows created, or changed past
    /// what a reply carries). Past them the read ends on the list it holds, every row of its last
    /// order read once, and what the Mac changed meanwhile comes with the next delta: a read under
    /// churn never chases it (the bench, 2026-12-08: 139 s and 13.4 MB for a cold relay read under
    /// 20 changes a second, against 44 s and 4.3 MB for pages).
    nonisolated static let syncChaseRounds = 2

    /// What a sync read came to.
    enum SyncedList: Sendable {
        /// The whole list, and the load that holds it (the next read's seed).
        case synced(Data, WorkspaceListLoad)
        /// The Mac's daemon answered a whole tree: the list, as an older daemon answers.
        case whole(Data)
        /// The held cursor is older than the Mac's ring (or another run of its daemon): the list is
        /// read as pages, never row by row from nothing.
        case needsPages
    }

    /// Reads the Mac's list with `workspace-list-sync-v1` from `seed` (a load that held the list
    /// at its cursor, for a `since`; an empty one for a read from nothing). `first` is the reply
    /// to `seed`'s first `since` when the caller holds it (a setup that sent it).
    ///
    /// Rows are read in the Mac's order, nearest the top first (a row that moved into the held top
    /// without its content is the first one asked), as many requests out at once as the link's
    /// window (``SyncWindow``) says; `prefix` gets the
    /// held top of the list each time it grows (``WorkspaceListLoad/prefixSnapshot()``). The read
    /// ends with a `since` after the last row read that finds nothing left to read; its reply
    /// gives the list's identity and `tree_revision`.
    nonisolated static func syncList(
        from seed: WorkspaceListLoad, first: Data? = nil,
        prefix: (@Sendable (Data) async -> Void)? = nil,
        progress: (@Sendable (WorkspaceListLoad) async -> Void)? = nil,
        request: @escaping @Sendable (Data) async throws -> Data
    ) async throws -> SyncedList {
        var load = seed
        load.markClean()
        let started = ContinuousClock.now
        let firstReply: Data
        if let first {
            firstReply = first
        } else {
            firstReply = try await request(JSONSerialization.data(withJSONObject: load.sinceParams))
        }
        // A held list the Mac's ring no longer reaches is read as pages; a load from nothing (tests,
        // and the reads before pages took cold loads) reads on from the inline rows.
        let held = seed.cursor != nil
        switch try load.apply(firstReply) {
        case .whole: return .whole(firstReply)
        case .tooOld where held: return .needsPages
        case .tooOld, .applied: break
        }
        var shown = 0
        var shownAt: ContinuousClock.Instant?
        // The top grows at most every `syncShowEvery` (a fast link answers many replies a frame;
        // each part is mapped and drawn whole), the first part at once.
        func show() async {
            guard let prefix, load.prefixCount > shown, load.prefixCount < load.order.count else { return }
            if let shownAt, ContinuousClock.now - shownAt < syncShowEvery { return }
            guard let part = try? load.prefixSnapshot() else { return }
            // The rig times a drop from the first rows a sync read has to show.
            if shown == 0 {
                ConnectTimeline.shared.mark("workspaces_sync_first_part", detail: "\(load.prefixCount) of \(load.order.count) rows")
            }
            shown = load.prefixCount
            shownAt = .now
            await prefix(part)
        }
        await show()
        enum Asked: Sendable {
            case rows([Int])
            /// True for the read's last word (sent with nothing else to ask).
            case since(Bool)
        }
        var window = SyncWindow(started: started)
        // A setup's reply was sent before `started`: its round trip is not this read's to measure.
        if first == nil { window.reply(bytes: firstReply.count, sent: started, now: .now) }
        do {
        return try await withThrowingTaskGroup(of: (Asked, Data, ContinuousClock.Instant).self) { group in
            var out = 0
            var sinceOut = false
            var rowsSinceSince = 0
            var replies = 0
            var rounds = 0
            func send(_ asked: Asked, _ params: [String: Any]) throws {
                let body = try JSONSerialization.data(withJSONObject: params)
                out += 1
                if case .since(_) = asked { sinceOut = true }
                let sent = ContinuousClock.now
                group.addTask { (asked, try await request(body), sent) }
            }
            while !load.isComplete, !(rounds >= syncChaseRounds && load.wholeHeld) {
                // Rows first, nearest the top first; a `since` when the rows are all held (the
                // read's last word) or every few replies while they are read.
                while out < window.limit {
                    let batch = load.nextBatch()
                    if !batch.isEmpty {
                        try send(.rows(batch), load.rowsParams(batch))
                        continue
                    }
                    if !sinceOut, load.asked.isEmpty, rounds < syncChaseRounds { try send(.since(true), load.sinceParams) }
                    break
                }
                if !sinceOut, rowsSinceSince >= syncSinceEvery, rounds < syncChaseRounds {
                    try send(.since(false), load.sinceParams)
                    rowsSinceSince = 0
                }
                guard let (asked, reply, sent) = try await group.next() else {
                    // Nothing out and nothing to ask: the order is held and settled, or empty.
                    if load.isComplete || rounds >= syncChaseRounds { break }
                    try send(.since(true), load.sinceParams)
                    continue
                }
                out -= 1
                replies += 1
                window.reply(bytes: reply.count, sent: sent, now: .now)
                guard replies <= syncMaxReplies else { throw WorkspaceListLoad.Malformed() }
                switch asked {
                case .rows(let ids):
                    rowsSinceSince += 1
                    switch try load.apply(reply, asked: ids) {
                    case .whole: group.cancelAll(); return .whole(reply)
                    case .tooOld where held: group.cancelAll(); return .needsPages
                    case .tooOld, .applied: break
                    }
                case .since:
                    sinceOut = false
                    rowsSinceSince = 0
                    let before = load.toRead
                    switch try load.apply(reply) {
                    case .whole: group.cancelAll(); return .whole(reply)
                    case .tooOld where held: group.cancelAll(); return .needsPages
                    case .tooOld, .applied: break
                    }
                    // A `since` that brought more to read (new ids, rows changed past what this read
                    // took) is a round of chasing the Mac; past the bound the order freezes.
                    if !load.isComplete, load.toRead > before {
                        rounds += 1
                        if rounds >= syncChaseRounds { load.orderFrozen = true }
                    }
                }
                await show()
                // What is held so far, kept after every reply (holding is a copy under a lock; the
                // disk write is debounced): a stall the coordinator ends by closing the channel
                // resumes from it, whoever sees the end first.
                await progress?(load.resumable)
            }
            group.cancelAll()
            let list = try load.snapshot()
            load.endRead()
            load.compact()
            return .synced(list, load)
        }
        } catch {
            // What was read stays read: the next line resumes from the cursor (B1 of the #77177
            // review: a drop at row 1,200 of 1,500 read from nothing again, and on a flaky link the
            // list never went live).
            throw SyncInterrupted(load: load.resumable, underlying: error)
        }
    }

    /// A sync read stopped midway; `load` is what it held, to resume from.
    struct SyncInterrupted: Error {
        let load: WorkspaceListLoad
        let underlying: any Error
    }
}
