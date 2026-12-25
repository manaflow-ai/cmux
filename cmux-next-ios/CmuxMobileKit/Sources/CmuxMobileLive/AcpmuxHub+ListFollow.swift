import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The chat list read once, then followed (Aziz, 2026-12-11).
///
/// Every new `acpmux` channel read the Mac's whole chat list again: the watch's first page, then
/// every later page to the list's end (`readRest`). On Aziz's Mac that was 9 `_acpmux/sessions`
/// replies of about 1 MB of text each per link-up, 181 of them in 79 minutes of chat traffic
/// (26.6 MB on the link, 67.7% of all chat bytes), against 43 link-ups, most on the relay, while
/// the phone already held every row from the connection before.
///
/// acpmux keeps its list as a row log with a cursor (acpmux `hub/row_log.rs`, capability
/// `session-list-follow-v1`, hq `docs/design/acpmux-session-list-row-log.md`): a list reply says
/// the position it is current to (`listSeq`) and the daemon run it belongs to (`listEpoch`), and
/// `_acpmux/watch {afterSeq, listEpoch}` answers the rows changed and the rows gone since
/// (`{follow: true, sessions, gone, listSeq, listEpoch, more}`), not the list. The Mac's own
/// sidebar and chat page follow it; the phone did not.
///
/// So the hub keeps the position of the last list reply it applied, once the list that reply
/// began is read to its end, and a later connection's watch follows from it. The Mac that cannot
/// follow the cursor (another daemon run, a cursor older than its log, an acpmux from before the
/// row log, which ignores `afterSeq`) answers the list's first page as it always did, and the hub
/// reads the list as before.
///
/// The cursor travels in a parameter of the Mac's phone host (`_cmuxFollow`, cmux-mobile-host
/// `acpmux_list_follow.rs`), which hands it to acpmux only while the phone may see the chats it
/// saw when it read the list; a Mac from before that host answers the list, as before.
///
/// The cursor moves only with a reply, never with a notice. The phone's host holds the rows of
/// chats that are not open for up to its pace (`acpmux_row_pace.rs`), acpmux drops notices for a
/// slow connection (`_acpmux/lagged`) and a link that dies loses the notices on their way, so a
/// notice's position says nothing about the ones before it. A follow from the last reply's
/// position names every row that changed since that reply, whichever notices came: a few rows
/// the phone already holds are sent again, and none is missed.
///
/// A lag on a live connection reads nothing more than before: the notices it dropped are among
/// the rows the next connection's follow names.
struct AcpmuxListCursor: Equatable, Sendable {
    /// The daemon run the position belongs to; a new run starts its positions over.
    var epoch: String
    /// The list position a reply was current to.
    var seq: Double

    /// A list or follow reply's position; nil from an acpmux that stamps none.
    /// A position kept from an earlier run (``AcpmuxListDisk``).
    init(epoch: String, seq: Double) {
        self.epoch = epoch
        self.seq = seq
    }

    init?(_ reply: JSONValue) {
        guard let epoch = reply["listEpoch"]?.stringValue, !epoch.isEmpty,
              let seq = reply["listSeq"]?.numberValue, seq >= 0, seq == seq.rounded() else { return nil }
        self.epoch = epoch
        self.seq = seq
    }
}

/// One `_acpmux/watch {afterSeq}` reply that is a follow (`follow: true`): the rows changed after
/// the cursor as the Mac has them now, the rows that went, the position it covers to, and whether
/// it was cut at a reply's size (`more`: follow again from `cursor`).
struct AcpmuxListFollow {
    var rows: [JSONValue]
    var gone: [(id: String, peer: String?)]
    var cursor: AcpmuxListCursor
    var more: Bool

    init?(_ reply: JSONValue) {
        guard reply["follow"] == .bool(true), let cursor = AcpmuxListCursor(reply),
              let rows = reply["sessions"]?.arrayValue else { return nil }
        self.rows = rows
        self.cursor = cursor
        gone = (reply["gone"]?.arrayValue ?? []).compactMap { row in
            guard let id = row["sessionId"]?.stringValue, !id.isEmpty else { return nil }
            return (id, row["peer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        }
        more = reply["more"] == .bool(true)
    }
}

extension AcpmuxHub {
    /// What an acpmux that stamps list positions and answers `afterSeq` lists in `initialize`.
    nonisolated static let followCapability = "session-list-follow-v1"

    /// The watch parameter the Mac's phone host reads and removes (cmux-mobile-host
    /// `acpmux_list_follow.rs`).
    nonisolated static let followParam = "_cmuxFollow"

    /// The watch a new connection sends: a follow from the position held, else a list read from
    /// its first page. Both name this hub's list (``listHolder``), so the Mac knows which list a
    /// later follow continues.
    var watchParams: JSONValue { followParams(listCursor) }

    /// `_acpmux/watch` on, following from `cursor` (nil: a list read). A follow carries the first
    /// page's `limit` too: a Mac that cannot follow the cursor answers its list, and that must be
    /// the first page, never the whole list.
    ///
    /// The cursor goes inside ``followParam``, not as acpmux's own `afterSeq`: the Mac's phone
    /// host passes it on only while this phone may see what it saw when it read the list (a chat
    /// the person hid from phones since is no row change, so no follow would take it away). A Mac
    /// from before that host passes the parameter to acpmux, which ignores it and answers the
    /// list: read as before.
    func followParams(_ cursor: AcpmuxListCursor?) -> JSONValue {
        var follow: [String: JSONValue] = ["holder": .string(listHolder)]
        if let cursor {
            follow["afterSeq"] = .number(cursor.seq)
            follow["listEpoch"] = .string(cursor.epoch)
        }
        return .object([
            "enabled": .bool(true), "limit": .number(Double(Self.firstPageRows)),
            Self.followParam: .object(follow),
        ])
    }

    /// What ``readFollow(_:on:told:timeout:)`` read.
    enum FollowRead {
        /// Follows, applied to their end: the rows changed and gone they named.
        case followed(rows: Int, gone: Int)
        /// The Mac answered its list (it cannot follow the cursor): the reply, a first page.
        case list(JSONValue)
    }

    /// Applies the follow `first` and the ones after it while the Mac says `more`, then keeps the
    /// position the last one covers to. A reply that is no follow is handed back as the list it
    /// is. `told`: the chats a notice told since the follow was asked, read at each reply; their
    /// rows are newer than the reply's. Throws what a read throws; the position held then stays,
    /// so the next follow reads the same rows again.
    func readFollow(_ first: JSONValue, on connection: AcpmuxConnection, told: () -> Set<String>,
                    timeout: Duration) async throws -> FollowRead {
        var reply = first
        var (rows, gone) = (0, 0)
        var last: Double?
        while true {
            guard let follow = AcpmuxListFollow(reply) else { return .list(reply) }
            guard self.connection === connection else { throw CancellationError() }
            if follow.more, let last, follow.cursor.seq <= last {
                throw AcpmuxConnection.RPCError(code: 0, message: "acpmux sent the session list position \(Int(last)) again",
                                                reason: "sessions.follow_stuck")
            }
            applyFollow(follow, told: told())
            rows += follow.rows.count
            gone += follow.gone.count
            guard follow.more else {
                listCursor = follow.cursor
                return .followed(rows: rows, gone: gone)
            }
            last = follow.cursor.seq
            reply = try await connection.request("_acpmux/watch", followParams(follow.cursor), timeout: timeout)
        }
    }

    /// Lays a follow over `sessions` in one write (a page's, which names no chat: a list re-checks
    /// the rows it shows). A chat in `told` keeps its row (a notice since the follow was asked is
    /// newer), and a chat purged on this connection stays gone. A row that went leaves; a kept
    /// chat among them is missing (``isMissing(_:)``).
    func applyFollow(_ follow: AcpmuxListFollow, told: Set<String>) {
        var next = sessions
        for value in follow.rows {
            guard let row = AcpmuxSession(value), !told.contains(row.id), !purgedSinceWatch.contains(row.id) else { continue }
            next[row.id] = row
            if missingIDs.contains(row.id) { missingIDs.remove(row.id) }
        }
        for row in follow.gone where !told.contains(row.id) {
            // The row of that machine only: another machine's chat may carry the same id.
            guard let held = next[row.id], held.peer == row.peer else { continue }
            next[row.id] = nil
            heard[row.id] = nil
            if kept.contains(row.id), !missingIDs.contains(row.id) { missingIDs.insert(row.id) }
        }
        if next != sessions {
            sessions = next
            capSessions()
        }
        pruneHeard()
    }

    /// The list a connection read to its end is the one `position` began (the watch's first page):
    /// a later connection follows from there. Not when acpmux dropped notices meanwhile: the rest's
    /// end let no row go on their account, so a row that went before `position` may still be held,
    /// and no follow from it would name that row. The next connection reads the list instead.
    func listRead(from position: AcpmuxListCursor?) {
        listCursor = droppedSinceWatch ? nil : position
    }

    /// The rows changed since the position held, read now on the live connection and laid over
    /// `sessions`: what a screen's refresh reads instead of the list's newest rows again (the
    /// Feed's pull to refresh read 600 rows, about 1 MB, each time). Callers that ask while one
    /// read is out share it. False when there is no position to follow from, or the Mac no longer
    /// follows it: the caller reads what it read before. Throws what the read throws.
    func followList(timeout: Duration) async throws -> Bool {
        if let out = listFollowing { return try await out.value }
        guard let cursor = listCursor, let connection, isReady else { return false }
        let read = Task { [weak self] () throws -> Bool in
            guard let self else { return false }
            defer {
                // A newer connection cleared both, and its own read may be out by now.
                if self.connection === connection {
                    self.listFollowing = nil
                    self.toldSinceFollow = nil
                }
            }
            // A notice from here on is newer than the follow's rows.
            self.toldSinceFollow = []
            let reply = try await connection.request("_acpmux/watch", followParams(cursor), timeout: timeout)
            guard self.connection === connection else { throw CancellationError() }
            guard case let .followed(rows, gone) = try await self.readFollow(reply, on: connection, told: { [weak self] in
                self?.toldSinceFollow ?? []
            }, timeout: timeout) else {
                // The Mac's log moved past the position: the rows held stand, and the next
                // connection reads the list.
                self.listCursor = nil
                return false
            }
            ConnectivityTelemetry.shared.record(.hub, "list_follow", outcome: .success, fields: [
                "rows": .number(Double(rows)), "gone": .number(Double(gone)), "refresh": .flag(true),
            ])
            if rows + gone > 0 { self.resolvePins() }
            return true
        }
        listFollowing = read
        return try await read.value
    }

    /// The newest ``AcpmuxSessionCap/newestRows`` chats the hub holds, in list order.
    var newestHeld: [AcpmuxSession] {
        Array(Self.seedOrder(Array(sessions.values)).prefix(AcpmuxSessionCap.newestRows))
    }
}
