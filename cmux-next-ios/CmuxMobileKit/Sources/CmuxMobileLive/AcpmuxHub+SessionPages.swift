import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import OSLog
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The chat list in pages (CMUX-563, after CMUX-49). The phone used to read the Mac's whole
/// list before it was ready: about 2.7 KB a chat, so a Mac with 500 chats sent 1.3 MB (and
/// one with tools on, 24 MB) through the link before the Feed or any chat could show, and on a
/// slow network the app sat on its loading screen. Now `_acpmux/watch` asks for the newest
/// ``firstPageRows`` (acpmux `Snapshot::page`, newest first, with the `nextCursor` of the rest),
/// the hub is ready with them, and the rest is read after, page by page, on the same
/// connection. An older acpmux that ignores `limit` answers whole, with no cursor: as before.
extension AcpmuxHub {
    /// Rows of the watch's first page: more than any first screen shows (Feed, chat lists).
    nonisolated static let firstPageRows = 100
    /// Rows of each later page.
    nonisolated static let laterPageRows = 500
    /// Tries of one later page before the rest stops (acpmux paces lists: `list.paced`).
    nonisolated static let pageTries = 4


    /// `cmuxMobile.settings.recentFirstList`: a connect reads the newest dozen chats and is ready
    /// on them; older pages only when asked (``readOlderChats()``). Unset: on for TestFlight and
    /// development builds, off for the App Store (Rust `chat_list_recent_first_default`).
    nonisolated static let recentFirstKey = "cmuxMobile.settings.recentFirstList"

    /// The list plan the app's setting picks.
    nonisolated static func settingsListPlan(defaults: UserDefaults = .standard, bundleID: String? = Bundle.main.bundleIdentifier) -> AcpmuxListPlan {
        #if canImport(CmuxMobileLinkFFI)
        let on = defaults.object(forKey: recentFirstKey) as? Bool ?? chatListRecentFirstDefault(bundleId: bundleID ?? "")
        return AcpmuxListPlan(recentFirst: on)
        #else
        return AcpmuxListPlan(recentFirst: defaults.bool(forKey: recentFirstKey))
        #endif
    }

    /// The watch's first page, as many rows as the plan's first page.
    var firstPageParams: JSONValue {
        .object(["enabled": .bool(true), "limit": .number(Double(listPlan.firstRows))])
    }

    /// The older chats are wanted (the person scrolled or searched, or a notification or a
    /// terminal tab names a chat not read yet): with recent first, the older pages are read now,
    /// from where the last read stopped, and on later connections until the list is whole.
    public func readOlderChats() {
        olderChatsAsked = true
        guard !listWhole, isReady, let connection, let cursor = unreadPages else { return }
        if let reading = restOfList, !reading.isCancelled { return }
        let held = Set(sessions.keys)
        let timeout = bindRequestTimeout
        restOfList = Task { [weak self] in
            await self?.readRest(after: cursor, on: connection, firstPage: held, timeout: timeout)
            guard let self, self.connection === connection else { return }
            self.restOfList = nil
        }
    }

    /// Asks open in chats past the first page, by their own small read
    /// (`_acpmux/sessions {pendingOnly}`), so none waits on the older pages. Their rows join the
    /// list. A Mac without `session-list-pending-v1` would answer the whole list: not asked.
    func seedOlderPending(_ connection: AcpmuxConnection, requestTimeout: Duration) async {
        guard !pendingListSeeded, !Task.isCancelled, self.connection === connection,
              capabilities.contains("session-list-pending-v1"),
              let reply = try? await connection.request("_acpmux/sessions", .object(["pendingOnly": .bool(true)]), timeout: requestTimeout),
              !Task.isCancelled, self.connection === connection else { return }
        var ids: Set<String> = []
        var added: [AcpmuxSession] = []
        for value in reply["sessions"]?.arrayValue ?? [] {
            guard let session = AcpmuxSession(value), !purgedSinceWatch.contains(session.id) else { continue }
            ids.insert(session.id)
            if sessions[session.id] == nil {
                sessions[session.id] = session
                added.append(session)
            }
        }
        if !added.isEmpty {
            onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
        }
        let complete = await seedPending(connection, requestTimeout: requestTimeout, among: ids)
        guard !Task.isCancelled, self.connection === connection else { return }
        pendingListSeeded = complete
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
    func applyFirstPage(_ rows: [JSONValue], whole: Bool) -> (ids: Set<String>, changed: Bool) {
        let previous = sessions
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
        listWhole = whole
        return (ids, next != previous)
    }

    /// Reads the list after `cursor` while `connection` is this hub's, adding each row a notice
    /// has not told already and that was not purged since. Once whole, the chats it does not
    /// list (gone while the phone was away) are let go, the Feed reads the whole list again,
    /// and the asks open in chats past the first page are read. A page acpmux refuses or that
    /// times out is asked again (after `retryAfterMs` when acpmux paces it) up to ``pageTries``
    /// times; then the rest stops, and the rows an earlier connection left that this one did
    /// not read are let go, since their state (a pending ask, a status) may be stale.
    func readRest(after cursor: String, on connection: AcpmuxConnection, firstPage: Set<String>, timeout: Duration) async {
        var listed = firstPage
        var cursors: Set<String> = [cursor]
        var next: String? = cursor
        var pages = 0
        let previous = sessions
        while let page = next {
            // Where a reconnect would go on from, should this connection end before the next page.
            unreadPages = page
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
            } catch {
                log.error("acpmux list page unreadable: \(String(describing: error), privacy: .public)")
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
            for value in rows {
                guard let session = AcpmuxSession(value) else { continue }
                listed.insert(session.id)
                guard !toldSinceWatch.contains(session.id), !purgedSinceWatch.contains(session.id) else { continue }
                setSession(session.id, session)
            }
            if let repeated = next, !cursors.insert(repeated).inserted {
                log.error("acpmux sent the session list cursor \(repeated, privacy: .public) again")
                await restStopped(on: connection, listed: listed, firstPage: firstPage, after: pages, timeout: timeout)
                return
            }
        }
        // A dropped notice may have been about a chat that moved above the cursor: none is let go.
        if !droppedSinceWatch {
            sessions = sessions.filter { listed.contains($0.key) || toldSinceWatch.contains($0.key) }
        }
        listWhole = true
        unreadPages = nil
        log.info("acpmux list whole, \(self.sessions.count, privacy: .public) sessions in \(pages + 1, privacy: .public) pages")
        ConnectivityTelemetry.shared.record(.hub, "list_whole", outcome: .success, fields: [
            "sessions": .number(Double(sessions.count)), "pages": .number(Double(pages + 1)),
        ])
        if sessions != previous {
            onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
        }
        await seedPending(connection, requestTimeout: timeout, among: listed.subtracting(firstPage))
    }

    /// The rest stopped short on a live connection: rows an earlier connection left that this
    /// one did not read are let go (their state, a pending ask or a status, may be stale), and
    /// the asks of the pages that were read are seeded. A connection that closed meanwhile lets
    /// nothing go: its rows stay for the next connection's first page.
    private func restStopped(on connection: AcpmuxConnection, listed: Set<String>, firstPage: Set<String>, after pages: Int, timeout: Duration) async {
        guard !Task.isCancelled, !(await connection.isClosed), self.connection === connection else { return }
        // Refused on a live connection: the next one reads the list from its first page.
        unreadPages = nil
        log.error("acpmux list rest stopped after \(pages, privacy: .public) pages")
        let previous = sessions
        sessions = sessions.filter { listed.contains($0.key) || toldSinceWatch.contains($0.key) }
        if sessions != previous {
            onWatchEvent?(.sessionsLoaded(Array(sessions.values)))
        }
        await seedPending(connection, requestTimeout: timeout, among: listed.subtracting(firstPage))
    }

    /// One later page, asked up to ``pageTries`` times; nil when every try failed, the
    /// connection was replaced, or the read was cancelled. A paced refusal waits the
    /// `retryAfterMs` acpmux names (at most 30 s), any other failure one second, then two.
    private func laterPage(_ cursor: String, on connection: AcpmuxConnection, timeout: Duration) async -> JSONValue? {
        for attempt in 1...Self.pageTries {
            do {
                return try await connection.request("_acpmux/sessions", .object([
                    "limit": .number(Double(listPlan.laterRows)), "cursor": .string(cursor),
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

/// How a connect reads the chat list, as Rust decides it (`chat_list_plan.rs`): the first page's
/// rows, the later pages' rows, whether the older pages wait until asked for, and whether open
/// asks in older chats come by `pendingOnly`. Without the Rust library (the Linux and macOS
/// test builds) the plan is as before: 100 rows, then the rest at once.
public struct AcpmuxListPlan: Equatable, Sendable {
    public var firstRows: Int
    public var laterRows: Int
    public var restOnDemand: Bool
    public var pendingByFilter: Bool
    let recentFirst: Bool

    public init(recentFirst: Bool) {
        self.recentFirst = recentFirst
        #if canImport(CmuxMobileLinkFFI)
        let plan = chatListPlan(recentFirst: recentFirst)
        (firstRows, laterRows) = (Int(plan.firstRows), Int(plan.laterRows))
        (restOnDemand, pendingByFilter) = (plan.restOnDemand, plan.pendingByFilter)
        #else
        (firstRows, laterRows, restOnDemand, pendingByFilter) = recentFirst ? (12, 500, true, true) : (100, 500, false, false)
        #endif
    }

    /// Whether to read the older pages now.
    public func readsRest(whole: Bool, asked: Bool) -> Bool {
        #if canImport(CmuxMobileLinkFFI)
        chatListReadsRest(plan: ChatListPlan(firstRows: UInt32(firstRows), laterRows: UInt32(laterRows),
                                             restOnDemand: restOnDemand, pendingByFilter: pendingByFilter),
                          whole: whole, asked: asked)
        #else
        !whole && (!restOnDemand || asked)
        #endif
    }
}
