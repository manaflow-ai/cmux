import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The hub's memory cap on chat summaries (MEM-CAP). The hub used to read the Mac's whole chat
/// list after the watch's first page and hold every row: a Mac with 10,000 chats sent about 27 MB
/// and the phone kept about 30 MB of summaries for as long as the app ran. Now it holds at most
/// ``limit`` of them, chosen in this order:
/// - every chat with an open source (a chat open on the phone);
/// - the ids screens pin (``AcpmuxSessionPins``, at most 256): the chats bound to the workspace
///   rows the phone holds (an unnamed chat tab and its row read as the chat's title), and a chat a
///   notification, a link or a tap asks a list to open;
/// - every chat with a pending ask (Needs You, the workspace rows' waiting state and the Feed's
///   asks read them: the set is kept whole);
/// - the newest, by `updatedAt` or by when a notice last told the hub of the chat, to fill the rest.
///
/// A Mac whose acpmux lists both ``pendingCapability`` and ``idsCapability`` is read only to
/// ``newestRows``, then its pending set (`_acpmux/sessions {pendingOnly: true}`) and the pinned
/// chats it did not list (`_acpmux/sessions {ids}`): about 3 MB on the link where the whole list
/// was 27 MB. An older acpmux is still read page by page (only the whole list says which chats
/// wait on an ask there), and each page's rows past the cap are let go once read, so its memory
/// stays capped too.
///
/// A Cloud machine's hub (`CloudChatRelay`) is not capped (``AcpmuxHub/capsSessions``): Cloud
/// chats draws its list from the rows that hub holds.
///
/// Pure, so the tests drive it.
struct AcpmuxSessionCap {
    /// The most chat summaries the hub holds. A summary is about 3 KB in memory, so this is about
    /// 3 MB however many chats the Mac has. It leaves room for the newest ``newestRows`` (what the
    /// Feed's history reads: `FeedStore.memoryLimit` is 500), 256 pinned ids, the chats that wait
    /// on an ask, and the chats the Mac tells of while the app runs.
    static let limit = 1024
    /// What a trim leaves (seven eighths of ``limit``): past the limit, rows go in a batch, so a
    /// notice that adds a chat does not sort the held rows every time.
    static let trimmedTo = 896
    /// The newest rows read from the list's pages before the hub stops reading (a Mac that lists
    /// both capabilities): the watch's first page and one more.
    static let newestRows = AcpmuxHub.firstPageRows + AcpmuxHub.laterPageRows
    /// `_acpmux/sessions {pendingOnly: true}`: every chat with a pending ask, never paged by count.
    static let pendingCapability = "session-list-pending-v1"
    /// `_acpmux/sessions {ids}`: the rows of up to ``idsPerRead`` chats by id, and the ids the Mac
    /// has no row for. An older acpmux ignores `ids` and answers its whole list, so it is never
    /// sent to one that does not list this.
    static let idsCapability = "session-list-ids-v1"
    /// The most ids one `{ids}` read asks for (acpmux takes 1 to 64).
    static let idsPerRead = 64
    /// Without `{ids}`: the most pinned chats one pass reads by `_acpmux/info` (each a chat's whole
    /// detail, tens of KB), and how many at a time. The rest stay unread (an unnamed chat tab reads
    /// as its agent) until the pins change again.
    static let infoReadsPerPass = 32
    static let infoReadsAtOnce = 4
    /// Seconds before a pinned chat whose read by id failed is asked for again by a pass the pins
    /// did not change for (a person asking again, a tap, reads it at once).
    static let unreadRetry: TimeInterval = 30

    /// The ids to let go of so `rows` fits: none while it holds at most ``limit``, else the oldest
    /// down to ``trimmedTo``. Never one of `kept` (open and pinned chats); a chat with a pending
    /// ask only after every other one (more than ``trimmedTo`` chats waiting on the person).
    /// `heard`: when a notice last told the hub of a chat, newer than its `updatedAt` for a chat
    /// whose change does not move it (an archive, a rename), so it is not the first to go.
    static func evictions(_ rows: [String: AcpmuxSession], keeping kept: Set<String>,
                          heard: [String: Date]) -> [String] {
        guard rows.count > limit else { return [] }
        let over = rows.count - trimmedTo
        let candidates = rows.values.compactMap { row -> (id: String, pending: Bool, at: Date)? in
            guard !kept.contains(row.id) else { return nil }
            let listed = row.updatedAt ?? row.lastTurnEndedAt ?? .distantPast
            return (row.id, row.pendingPermissions > 0, max(listed, heard[row.id] ?? .distantPast))
        }
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.pending != rhs.pending { return !lhs.pending }
            return lhs.at != rhs.at ? lhs.at < rhs.at : lhs.id > rhs.id
        }
        return ordered.prefix(over).map(\.id)
    }
}

/// The chat ids screens need the hub to hold (MEM-CAP), by holder: each holder's ids replace its
/// last, and all of them together are at most ``limit``. Pure, so the tests drive it.
struct AcpmuxSessionPins: Equatable {
    /// The most ids pinned at once (paging design 3.5: "up to 256 ids screens pin").
    static let limit = 256

    private var holders: [String: [String]] = [:]
    /// Every holder's ids, at most ``limit``.
    private(set) var ids: Set<String> = []

    /// Sets `holder`'s ids, in its order (an empty list lets them go); whether ``ids`` changed.
    mutating func set(_ list: [String], for holder: String) -> Bool {
        var seen = Set<String>()
        let unique = list.filter { !$0.isEmpty && seen.insert($0).inserted }
        holders[holder] = unique.isEmpty ? nil : Array(unique.prefix(Self.limit))
        let next = Self.union(holders)
        guard next != ids else { return false }
        ids = next
        return true
    }

    /// The holders' ids, the holders with the fewest first (a chat a link opens goes in before a
    /// list's rows), each holder's in its own order, up to ``limit``.
    private static func union(_ holders: [String: [String]]) -> Set<String> {
        var ids = Set<String>()
        for (_, list) in holders.sorted(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }) {
            for id in list {
                guard ids.count < limit else { return ids }
                ids.insert(id)
            }
        }
        return ids
    }
}

extension AcpmuxHub {
    /// Who pins chats in the hub (``pin(_:for:)``): each holder's ids replace its last.
    public struct PinHolder: Hashable, Sendable {
        public let name: String
        public init(_ name: String) { self.name = name }
        /// The chats bound to the workspace rows the phone holds: an unnamed chat tab and its row
        /// read as the chat's title.
        public static let workspaceRows = PinHolder("workspaceRows")
        /// The chat a notification or a link asked a list to open.
        public static let preferredChat = PinHolder("preferredChat")
        /// A chat the person tapped in a list.
        public static let openedChat = PinHolder("openedChat")
    }

    /// Keeps `ids` in the hub for `holder` (its last ids let go): they are never let go for the
    /// cap, and the ones the hub does not hold are read by id once it is ready (``isResolving(_:)``
    /// while they are). An id the Mac has no chat for is ``isMissing(_:)``.
    /// Pinning the same ids again reads the ones still unread: a read by id that failed (a
    /// timeout) is tried again when the screen asks again (a second tap), not only when the pins
    /// change.
    public func pin(_ ids: [String], for holder: PinHolder) {
        if pins.set(ids, for: holder.name) {
            let kept = kept
            if !missingIDs.isSubset(of: kept) { missingIDs.formIntersection(kept) }
        }
        // A screen asking for a chat (not the workspace rows, set on every tree) tries a failed
        // read again at once.
        if holder != .workspaceRows { for id in ids { unreadSince[id] = nil } }
        resolvePins()
    }

    /// The ids screens pin now.
    public var pinnedIDs: Set<String> { pins.ids }

    /// The Mac said it has no chat `id` (an `{ids}` read, or the whole list read without it).
    public func isMissing(_ id: String) -> Bool { missingIDs.contains(id) }

    /// A kept chat `id` the hub does not hold yet is being read: by id now, or by the end of the
    /// list read under way on this connection, which reads the kept chats it did not list.
    public func isResolving(_ id: String) -> Bool {
        resolvingIDs.contains(id) || (readingRest && sessions[id] == nil && kept.contains(id))
    }

    /// Whether this Mac's chat list is read capped (``AcpmuxSessionCap``): the newest pages, the
    /// pending set and pinned chats by id, not every page.
    var readsCapped: Bool {
        capsSessions && capabilities.contains(AcpmuxSessionCap.pendingCapability) && capabilities.contains(AcpmuxSessionCap.idsCapability)
    }

    /// The chats the cap never lets go: the pinned ones and the ones open on the phone.
    var kept: Set<String> { pins.ids.union(liveSources.map(\.sessionID)) }

    /// Lets go of the rows past the cap (``AcpmuxSessionCap/evictions(_:keeping:heard:)``) without
    /// telling anyone: a chat let go is not a change of it (a list showing it keeps its row; a
    /// list that asks for its live state gets nil, as for any chat the hub never held), so no
    /// revision moves. The list is no longer held whole. Returns how many went.
    /// `protecting`: ids this write just named as changed (a follow's rows): never let go in the
    /// same pass, so a list told of them never reads them as gone. The hub may hold more than the
    /// cap until the next write past it.
    @discardableResult
    func capSessions(protecting: Set<String> = []) -> Int {
        guard capsSessions, sessions.count > AcpmuxSessionCap.limit else { return 0 }
        let drop = AcpmuxSessionCap.evictions(sessions, keeping: kept.union(protecting), heard: heard)
        guard !drop.isEmpty else { return 0 }
        var next = sessions
        var pending = 0
        for id in drop {
            if next.removeValue(forKey: id)?.pendingPermissions ?? 0 > 0 { pending += 1 }
        }
        evicting = true
        sessions = next
        evicting = false
        pruneHeard()
        if listWhole { listWhole = false }
        evictedCount &+= drop.count
        if pending > 0 {
            log.error("acpmux cap let go \(pending, privacy: .public) chats that wait on an ask")
        }
        return drop.count
    }

    /// Lets go of what ``heard`` says of chats the hub no longer holds.
    func pruneHeard() {
        if heard.count > sessions.count || heard.keys.contains(where: { sessions[$0] == nil }) {
            heard = heard.filter { sessions[$0.key] != nil }
        }
    }

    /// Reads the kept chats (pinned, open) the hub does not hold, unless the list is still being
    /// read on this connection (its end reads them) or the hub holds the Mac's whole list (they are
    /// missing).
    func resolvePins() {
        guard isReady, let connection, !readingRest else { return }
        let now = Date()
        let wanted = kept.filter {
            sessions[$0] == nil && !missingIDs.contains($0) && !resolvingIDs.contains($0)
                && (unreadSince[$0].map { now.timeIntervalSince($0) >= AcpmuxSessionCap.unreadRetry } ?? true)
        }
        guard !wanted.isEmpty else { return }
        if listWhole {
            missingIDs.formUnion(wanted)
            return
        }
        // Without `{ids}` one pass reads at most ``AcpmuxSessionCap/infoReadsPerPass``: only those
        // are loading; the rest are asked for on a later pass.
        var asked = wanted.sorted()
        if !capabilities.contains(AcpmuxSessionCap.idsCapability) { asked = Array(asked.prefix(AcpmuxSessionCap.infoReadsPerPass)) }
        resolvingIDs.formUnion(asked)
        Task { [weak self] in
            guard let self else { return }
            let read = await self.readByID(asked, on: connection, timeout: .seconds(20))
            // A newer connection cleared these and reads them itself (``bind``); a connection
            // that only closed leaves nothing to wait on.
            guard self.connection === connection || self.connection == nil else { return }
            self.resolvingIDs.subtract(asked)
            // An id the read did not answer waits ``AcpmuxSessionCap/unreadRetry`` before the
            // next pass asks again (pins are set on every tree the Mac sends).
            let got = Set(read.map(\.id))
            for id in asked where !got.contains(id) && !self.missingIDs.contains(id) { self.unreadSince[id] = Date() }
            for id in got { self.unreadSince[id] = nil }
            if !read.isEmpty, self.connection === connection { self.onWatchEvent?(.sessionsRead(read)) }
        }
    }

    /// Reads `ids` by id on `connection` and lays the rows over `sessions` (a notice told since the
    /// watch began is newer; a chat purged since stays gone): `{ids}` in reads of
    /// ``AcpmuxSessionCap/idsPerRead`` when the Mac lists ``AcpmuxSessionCap/idsCapability``, else
    /// `_acpmux/info` for at most ``AcpmuxSessionCap/infoReadsPerPass`` of them,
    /// ``AcpmuxSessionCap/infoReadsAtOnce`` at a time. Returns the rows read (``layRead(_:missing:)``);
    /// the ids the Mac named missing are ``isMissing(_:)``. A read that fails leaves its ids unread.
    func readByID(_ ids: [String], on connection: AcpmuxConnection, timeout: Duration) async -> [AcpmuxSession] {
        var read: [AcpmuxSession] = []
        if capabilities.contains(AcpmuxSessionCap.idsCapability) {
            for start in stride(from: 0, to: ids.count, by: AcpmuxSessionCap.idsPerRead) {
                let chunk = Array(ids[start..<min(start + AcpmuxSessionCap.idsPerRead, ids.count)])
                guard !Task.isCancelled, self.connection === connection else { break }
                do {
                    let reply = try await connection.request("_acpmux/sessions", .object([
                        "ids": .array(chunk.map(JSONValue.string)),
                    ]), timeout: timeout)
                    guard self.connection === connection else { break }
                    let rows = (reply["sessions"]?.arrayValue ?? []).compactMap(AcpmuxSession.init)
                    let missing = (reply["missing"]?.arrayValue ?? []).compactMap(\.stringValue)
                    read += layRead(rows, missing: missing)
                } catch {
                    log.error("acpmux read of \(chunk.count, privacy: .public) chats by id failed: \(String(describing: error), privacy: .public)")
                }
            }
            return read
        }
        let asked = Array(ids.prefix(AcpmuxSessionCap.infoReadsPerPass))
        var rows: [AcpmuxSession] = []
        for start in stride(from: 0, to: asked.count, by: AcpmuxSessionCap.infoReadsAtOnce) {
            let batch = asked[start..<min(start + AcpmuxSessionCap.infoReadsAtOnce, asked.count)]
            guard !Task.isCancelled, self.connection === connection else { return [] }
            rows += await withTaskGroup(of: AcpmuxSession?.self) { group in
                for id in batch {
                    group.addTask {
                        let reply = try? await connection.request("_acpmux/info", .object([
                            "sessionId": .string(id), "waitLogs": .bool(false),
                        ]), timeout: timeout)
                        return reply.flatMap(AcpmuxSession.init)
                    }
                }
                var read: [AcpmuxSession] = []
                for await row in group { if let row { read.append(row) } }
                return read
            }
        }
        guard self.connection === connection else { return [] }
        return layRead(rows, missing: [])
    }

    /// Rows read by id or as the pending set, laid over `sessions` in one write (a page's, which
    /// names no chat: a list re-checks the rows it shows), unless a notice told the chat since the
    /// watch began (newer) or it was purged since. Returns the rows as the hub holds them after,
    /// purged ones left out: current on this connection, whether or not they changed what the hub
    /// held. A chat a notice told keeps the notice's row, and that is the row returned: a read
    /// that left while the notice was on its way must not say an ask the notice brought is gone.
    func layRead(_ rows: [AcpmuxSession], missing: [String]) -> [AcpmuxSession] {
        var next = sessions
        var read: [AcpmuxSession] = []
        for row in rows where !purgedSinceWatch.contains(row.id) {
            if missingIDs.contains(row.id) { missingIDs.remove(row.id) }
            if toldSinceWatch.contains(row.id), let told = next[row.id] {
                read.append(told)
                continue
            }
            read.append(row)
            next[row.id] = row
        }
        for id in missing where next[id] == nil && !missingIDs.contains(id) { missingIDs.insert(id) }
        if next != sessions {
            sessions = next
            capSessions()
        }
        return read
    }

    /// Every chat with a pending ask on `connection` (``pendingPages(_:)``); nil when a read
    /// failed or the connection was replaced meanwhile.
    func readPendingSet(on connection: AcpmuxConnection, timeout: Duration) async -> [AcpmuxSession]? {
        do {
            let rows = try await Self.pendingPages { try await connection.request("_acpmux/sessions", $0, timeout: timeout) }
            return self.connection === connection ? rows : nil
        } catch {
            log.error("acpmux pending list unreadable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Every chat with a pending ask on the Mac now (`_acpmux/sessions {pendingOnly: true}`), when
    /// its acpmux serves that (``AcpmuxSessionCap/pendingCapability``); nil when it does not. The
    /// Feed's refresh reads it beside the rows the hub holds (MEM-CAP: the hub holds a capped set).
    public func pendingChats(timeout: Duration) async throws -> [AcpmuxSession]? {
        guard capabilities.contains(AcpmuxSessionCap.pendingCapability) else { return nil }
        return try await Self.pendingPages { try await self.request("_acpmux/sessions", $0, timeout: timeout) }
    }

    /// The newest ``AcpmuxSessionCap/newestRows`` chats, for the Feed's refresh. From a Mac whose
    /// list the hub follows: the rows it holds, after one read of the rows changed since. From any
    /// other: one `_acpmux/sessions {limit}` page (which acpmux may cut shorter by bytes), not
    /// laid into the hub, instead of the whole list.
    public func newestChats(timeout: Duration) async throws -> [AcpmuxSession] {
        // A list the hub follows is brought up to now by the rows changed since, and the newest
        // rows are the ones held (`AcpmuxHub+ListFollow.swift`).
        if try await followList(timeout: timeout) { return newestHeld }
        let reply = try await request("_acpmux/sessions", .object([
            "limit": .number(Double(AcpmuxSessionCap.newestRows)),
        ]), timeout: timeout)
        return try AcpmuxConnection.pageRows(reply).compactMap(AcpmuxSession.init)
    }

    /// `_acpmux/sessions {pendingOnly: true}`'s pages by cursor through `ask`. Throws what a read
    /// throws, and a cursor acpmux sent twice.
    static func pendingPages(_ ask: (JSONValue) async throws -> JSONValue) async throws -> [AcpmuxSession] {
        var rows: [AcpmuxSession] = []
        var cursor: String?
        var cursors: Set<String> = []
        repeat {
            var params: [String: JSONValue] = ["pendingOnly": .bool(true)]
            if let cursor { params["cursor"] = .string(cursor) }
            let reply = try await ask(.object(params))
            rows += try AcpmuxConnection.pageRows(reply).compactMap(AcpmuxSession.init)
            cursor = try AcpmuxConnection.nextCursor(reply)
            if let repeated = cursor, !cursors.insert(repeated).inserted {
                throw LinkError(code: "bad_reply", message: "acpmux sent the pending list cursor \(repeated) again")
            }
        } while cursor != nil
        return rows
    }
}
