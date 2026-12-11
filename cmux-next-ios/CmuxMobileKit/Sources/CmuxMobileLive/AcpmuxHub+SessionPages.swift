import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The chat list in pages (CMUX-563, after CMUX-49). The phone used to read the Mac's whole
/// list before it was ready: about 2.7 KB a chat, so a Mac with 500 chats sent 1.3 MB (and
/// one with tools on, 24 MB) through the link before the Feed or any chat could show, and on a
/// slow network the app sat on its loading screen. Now `_acpmux/watch` asks for the newest
/// ``firstPageRows`` (acpmux `Snapshot::page`, newest first, with the `nextCursor` of the rest),
/// the hub is ready with them, and the rest is read after, page by page, on the same
/// connection. An older acpmux that ignores `limit` answers whole, with no cursor: as before.
///
/// The hub holds at most ``AcpmuxSessionCap/limit`` of the rows (MEM-CAP,
/// `AcpmuxHub+SessionCap.swift`). A Mac that serves its pending set and rows by id is read only
/// to its newest ``AcpmuxSessionCap/newestRows``; an older one page by page to its end, the rows
/// past the cap let go as they come.
extension AcpmuxHub {
    /// Rows of the watch's first page. The newest dozen make the first screen ready quickly.
    nonisolated static let firstPageRows = 12
    /// Rows of each later page.
    nonisolated static let laterPageRows = 500
    /// Tries of one later page before the rest stops (acpmux paces lists: `list.paced`).
    nonisolated static let pageTries = 4

    /// The watch, on, with the newest ``firstPageRows`` rows and the cursor of the rest (nil:
    /// the list is whole).
    nonisolated static let firstPageParams: JSONValue = .object([
        "enabled": .bool(true), "limit": .number(Double(firstPageRows)),
    ])

    /// Starts the deferred older-page read exactly once for the current connection.
    public func readOlderChats() {
        olderChatsAsked = true
        guard isReady, !listWhole, !readingRest, let connection, let cursor = unreadPages else { return }
        readingRest = true
        let firstPage = recentPageIDs
        let timeout = bindRequestTimeout
        restOfList = Task { [weak self] in
            await self?.readRest(after: cursor, on: connection, firstPage: firstPage, timeout: timeout)
            guard let self, self.connection === connection else { return }
            self.restOfList = nil
        }
    }

    /// The answer to a ``AcpmuxConnection/submit(_:_:)``ed request, within `timeout`.
    nonisolated static func reply(_ connection: AcpmuxConnection, _ id: Int, _ method: String,
                                  timeout: Duration) async throws -> JSONValue {
        try await LinkDeadline.run(
            timeout: timeout,
            timeoutError: LinkError(code: "timeout", message: "no reply to \(method)"),
            operation: { try await connection.reply(to: id) }
        )
    }

    /// Puts the first page in `sessions` and returns its ids. A whole list replaces what an
    /// earlier connection left; a first page keeps those rows until the rest is read
    /// (``readRest(after:on:firstPage:timeout:)`` lets go of the ones gone), so a reconnect
    /// does not hide older chats for a moment. A row a notice already told is older than the
    /// notice, and a chat purged since the watch began stays gone.
    func applyFirstPage(_ rows: [JSONValue], whole: Bool) -> Set<String> {
        var next = whole ? [:] : sessions
        var ids: Set<String> = []
        for value in rows {
            guard let session = AcpmuxSession(value), !purgedSinceWatch.contains(session.id) else { continue }
            ids.insert(session.id)
            next[session.id] = toldSinceWatch.contains(session.id) ? sessions[session.id] ?? session : session
        }
        if whole {
            for id in toldSinceWatch where next[id] == nil { next[id] = sessions[id] }
        }
        sessions = next
        if listWhole != whole { listWhole = whole }
        // Whole: a kept chat it does not list is gone (the cap may trim the rows, never the answer).
        if whole {
            let gone = kept.filter { next[$0] == nil && !missingIDs.contains($0) }
            if !gone.isEmpty { missingIDs.formUnion(gone) }
        }
        capSessions()
        pruneHeard()
        return ids
    }

    /// Reads the list after `cursor` while `connection` is this hub's, adding each row a notice
    /// has not told already and that was not purged since, the rows past the cap let go as they
    /// come (``capSessions(protecting:)``).
    ///
    /// A Mac that lists `session-list-pending-v1` and `session-list-ids-v1` (``readsCapped``) is
    /// read only to ``AcpmuxSessionCap/newestRows``: then its every chat with a pending ask
    /// (`{pendingOnly: true}`) and, by id, the pinned and open chats the pages did not list. Any
    /// other Mac is read to the end, as only its whole list says which chats wait on an ask.
    ///
    /// Then the rows an earlier connection left that this one neither listed, read nor was told
    /// of are let go (gone while the phone was away, or their state stale), the Feed reads the held
    /// list again, and the asks open in chats past the first page are read. A page acpmux refuses
    /// or that times out is asked again (after `retryAfterMs` when acpmux paces it) up to
    /// ``pageTries`` times; then the rest stops, and the rows an earlier connection left that this
    /// one did not read are let go, since their state (a pending ask, a status) may be stale.
    func readRest(after cursor: String, on connection: AcpmuxConnection, firstPage: Set<String>, timeout: Duration) async {
        var listed = firstPage
        var cursors: Set<String> = [cursor]
        var next: String? = cursor
        var pages = 0
        let capped = readsCapped
        while let page = next {
            if capped, listed.count >= AcpmuxSessionCap.newestRows { break }
            guard let reply = await laterPage(page, on: connection, timeout: timeout) else {
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
            guard !Task.isCancelled, self.connection === connection else { return }
            pages += 1
            let rows: [JSONValue]
            do {
                rows = try AcpmuxConnection.pageRows(reply)
                next = try AcpmuxConnection.nextCursor(reply)
                unreadPages = next
            } catch {
                log.error("acpmux list page unreadable: \(String(describing: error), privacy: .public)")
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
            // One write a page, which names no chat (a list that shows chats checks each again): a
            // row the cap lets go at once must never read as a chat that went.
            var held = sessions
            for value in rows {
                guard let session = AcpmuxSession(value) else { continue }
                listed.insert(session.id)
                guard !toldSinceWatch.contains(session.id), !purgedSinceWatch.contains(session.id) else { continue }
                held[session.id] = session
            }
            if held != sessions { sessions = held }
            capSessions()
            if let repeated = next, !cursors.insert(repeated).inserted {
                log.error("acpmux sent the session list cursor \(repeated, privacy: .public) again")
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
        }
        let read = next == nil ? "whole" : "capped"
        if next != nil {
            // Capped: every chat with a pending ask, then the pinned and open chats not listed.
            guard let pending = await readPendingSet(on: connection, timeout: timeout) else {
                guard !Task.isCancelled, self.connection === connection else { return }
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
            guard !Task.isCancelled, self.connection === connection else { return }
            listed.formUnion(layRead(pending, missing: []).map(\.id))
            // The pending set is whole: a held row it leaves out waits on no ask (an earlier
            // connection's row of an ask answered while the phone was away), unless a notice
            // since says otherwise.
            let waitingNow = Set(pending.map(\.id))
            var settled = sessions
            for (id, row) in sessions where row.pendingPermissions > 0 && !waitingNow.contains(id) && !toldSinceWatch.contains(id) {
                settled[id]?.pendingPermissions = 0
            }
            if settled != sessions { sessions = settled }
            let unlisted = kept.subtracting(listed).subtracting(toldSinceWatch).filter { !missingIDs.contains($0) }
            if !unlisted.isEmpty {
                resolvingIDs.formUnion(unlisted)
                let rows = await readByID(unlisted.sorted(), on: connection, timeout: timeout)
                guard !Task.isCancelled, self.connection === connection else { return }
                resolvingIDs.subtract(unlisted)
                listed.formUnion(rows.map(\.id))
                // A kept chat whose read failed keeps the row an earlier connection left (an open
                // chat, a workspace row's title), not none; a later pass reads it again.
                let failed = unlisted.filter { sessions[$0] != nil && !listed.contains($0) && !missingIDs.contains($0) }
                listed.formUnion(failed)
                for id in unlisted where !listed.contains(id) && !missingIDs.contains(id) { unreadSince[id] = Date() }
            }
        } else if !droppedSinceWatch {
            // The whole list: a kept chat it did not list is gone.
            let gone = kept.subtracting(listed).filter { sessions[$0] == nil && !missingIDs.contains($0) }
            if !gone.isEmpty { missingIDs.formUnion(gone) }
        }
        // A dropped notice may have been about a chat that moved above the cursor: none is let go.
        if !droppedSinceWatch {
            let current = sessions.filter { listed.contains($0.key) || toldSinceWatch.contains($0.key) }
            if current.count != sessions.count { sessions = current }
            pruneHeard()
        }
        let whole = next == nil && !listed.contains { sessions[$0] == nil && !purgedSinceWatch.contains($0) }
        if listWhole != whole { listWhole = whole }
        if next == nil { unreadPages = nil }
        readingRest = false
        log.info("acpmux list \(read, privacy: .public), \(self.sessions.count, privacy: .public) sessions held of \(listed.count, privacy: .public) read in \(pages + 1, privacy: .public) pages")
        ConnectivityTelemetry.shared.record(.hub, "list_whole", outcome: .success, fields: [
            "sessions": .number(Double(sessions.count)), "pages": .number(Double(pages + 1)),
            "listed": .number(Double(listed.count)), "capped": .flag(next != nil),
        ])
        onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
        resolvePins()
        await seedPending(connection, requestTimeout: timeout, among: listed.subtracting(firstPage))
    }

    /// The rest stopped short on a live connection: rows an earlier connection left that this
    /// one did not read are let go (their state, a pending ask or a status, may be stale), and
    /// the asks of the pages that were read are seeded. A connection that closed meanwhile lets
    /// nothing go: its rows stay for the next connection's first page.
    private func restStopped(on connection: AcpmuxConnection, listed: Set<String>, firstPage: Set<String>, after pages: Int, timeout: Duration) async {
        guard !Task.isCancelled, !(await connection.isClosed), self.connection === connection else { return }
        log.error("acpmux list rest stopped after \(pages, privacy: .public) pages")
        readingRest = false
        sessions = sessions.filter { listed.contains($0.key) || toldSinceWatch.contains($0.key) }
        pruneHeard()
        onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
        resolvePins()
        await seedPending(connection, requestTimeout: timeout, among: listed.subtracting(firstPage))
    }

    /// One later page, asked up to ``pageTries`` times; nil when every try failed, the
    /// connection was replaced, or the read was cancelled. A paced refusal waits the
    /// `retryAfterMs` acpmux names (at most 30 s), any other failure one second, then two.
    private func laterPage(_ cursor: String, on connection: AcpmuxConnection, timeout: Duration) async -> JSONValue? {
        for attempt in 1...Self.pageTries {
            do {
                return try await connection.request("_acpmux/sessions", .object([
                    "limit": .number(Double(Self.laterPageRows)), "cursor": .string(cursor),
                ]), timeout: timeout)
            } catch {
                guard attempt < Self.pageTries, !Task.isCancelled, self.connection === connection, !(await connection.isClosed) else { return nil }
                let paced = (error as? AcpmuxConnection.RPCError)?.retryAfterMs
                let wait = Duration.milliseconds(min(paced ?? 1000 * attempt, 30_000))
                log.info("acpmux list page \(attempt, privacy: .public) failed, again in \(String(describing: wait), privacy: .public): \(String(describing: error), privacy: .public)")
                // A bounded backoff between tries of a request acpmux paced, not a synchronization.
                do { try await Task.sleep(for: wait) } catch { return nil }
            }
        }
        return nil
    }
}
