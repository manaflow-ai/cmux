public import CmuxNextAgentActivity
public import CmuxNextBridge
import CmuxNextWakeups
import Foundation
import os

/// Every local acpmux session's turn state for the working and needs-input
/// indicators (`AgentTurnStateStore`): one long-lived `_acpmux/watch`
/// connection whose `_acpmux/session_changed` pushes keep it current, so
/// nothing polls. It starts with the app's Chats feed (`ChatsFeed.started`).
/// When the socket is absent it waits for a directory change on the socket's
/// path; a lost connection holds the states through a short gap (``gapHold``) and reconnects with `Backoff`. An acpmux that
/// follows a cursor (`session-list-follow-v1`, ``AgentListFollow``) is then asked only the rows
/// changed since, laid over the list the feed held.
@MainActor
public final class AgentTurnStateFeed {
    /// The app's one feed (nil until `ChatsFeed.started` makes it).
    public static var shared: AgentTurnStateFeed?
    /// Each drain's line count and main-actor time (the App's `debug.timings`, cx-9c8m.6).
    public static var drained: ((Int, Duration) -> Void)?
    /// A session the app's own acpmux deleted (``deletesSession(_:)``): the app deletes what it
    /// kept for it (its chat uploads).
    public static var purged: ((String) -> Void)?

    /// Whether a `_acpmux/session_changed`'s params say this acpmux deleted one of its own chats:
    /// `purged`, but not a peer's or the Cloud VM's row (`peer`: that daemon's copy left, as every
    /// chat's does when a Cloud lease ends, under the chat's own id) and not the closed copy Bring
    /// Back replaces under the same id (`replaced`). Those chats still exist.
    public nonisolated static func deletesSession(_ params: [String: Any]) -> Bool {
        params["kind"] as? String == "purged" && params["peer"] == nil && params["replaced"] as? Bool != true
    }

    private let socket: String
    private let turns: AgentTurnStateStore
    /// The store's source of this watch (``AgentTurnStateStore/localSource`` for the app's
    /// own acpmux, else the mirrored host).
    private let source: String
    private let lanes: AgentLaneStore
    /// A session of acpmux peer `peer` changed on the app's own acpmux (not a mirror's), `stale`
    /// when the peer dropped and its rows turned unreachable: its sessions change when it connects
    /// and when it drops. The app offers a peer that connects later to the daemon update
    /// (`DaemonUpdates.peerSessionChanged`). Called once per such change: keep it O(1).
    private let peerSessionChanged: (@MainActor (_ peer: String, _ stale: Bool) -> Void)?
    private var subscription: AgentActivityLineConnection?
    private var directoryWatch: (any DispatchSourceFileSystemObject)?
    private var watchedDirectory: String?
    private var reconnect: Task<Void, Never>?
    /// The clear a closed watch runs once it stayed closed past ``gapHold``.
    private let gapClear = DemandTimer(owner: "agent-turn-states.gap-hold")
    /// How long a closed watch's states stay on screen for the reconnect to replace them: a daemon
    /// handover's new acpmux answers well within it, and the pane's own quiet window is as long
    /// (hostRetry.ts `RECONNECT_LINE_AFTER_MS`).
    private let gapHold: Duration
    private var backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(30))
    /// This connection's usage read (``usageRequest(cursor:)``): its numbers until the watch's page
    /// arrives (the page would replace them), whether the page did, and the pages it read.
    private var usageRead: (numbers: [String: AgentChatDetail], paged: Bool, pages: Int) = ([:], false, 0)
    /// A watch result whose later pages are still being read (``AgentWatchPage``): the pages so far,
    /// what a push changed meanwhile (newer than the pages, so kept: this Mac's sessions by id, a
    /// peer's rows by session id and peer) and the cursors asked.
    /// `notices`: those pushes, laid over the list the feed holds (`held`) once it is whole.
    private var paging: (page: AgentWatchPage, changed: Set<String>, changedPeers: [String: Set<String>], cursors: Set<String>,
                         notices: [Message])?
    /// The list position applied and whether acpmux follows one: kept across reconnects.
    private var listFollow = AgentListFollow()
    /// The whole list as last applied (a page or a follow, and every push since), kept across
    /// reconnects while a cursor is: a follow's rows are laid over it.
    private var held: AgentWatchPage?
    /// The cursor of the later page asked last (nil: the watch's first page): a refused one is
    /// asked again from there (``retryPage()``), never the whole list from its start.
    private var pageAsked: String?
    /// A refused page's wait before it is asked again (acpmux paces list reads, `list.paced`).
    private var pageRetry: Task<Void, Never>?
    private var pageBackoff = Backoff(initial: .milliseconds(500), maximum: .seconds(30))
    /// A list read again on the open connection after dropped lines (``resync()``) and not yet whole.
    private var resyncing = false
    /// The store holds this connection's whole list (a whole page or a follow applied since it
    /// opened): a follow then lays only the rows it changed (``applyPage(_:keeping:keepingPeers:only:)``).
    /// A closed watch clears the live states (``lost(_:)``), so its first follow lays every row.
    private var storeWhole = false
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-turn-states")

    /// - Parameters:
    ///   - socketPath: The acpmux socket to watch.
    ///   - turns: The store the watch writes.
    ///   - lanes: The activity lanes the watch writes; a mirrored acpmux's watch passes its own
    ///     store, since a page replaces every lane.
    ///   - mirroring: Nil for this Mac's own acpmux; else the host (`chief:<id>`) of another
    ///     acpmux on this Mac whose chats the store also mirrors.
    ///   - peerSessionChanged: each change of an acpmux peer's session on this Mac's own acpmux.
    ///   - gapHold: how long a closed watch's states stay shown for its reconnect (``gapHold``).
    public init(socketPath: String, turns: AgentTurnStateStore = .shared, lanes: AgentLaneStore = .shared,
                mirroring host: String? = nil, peerSessionChanged: (@MainActor (_ peer: String, _ stale: Bool) -> Void)? = nil,
                gapHold: Duration = .seconds(10)) {
        socket = socketPath
        self.gapHold = gapHold
        self.turns = turns
        self.lanes = lanes
        self.peerSessionChanged = peerSessionChanged
        lanes.socketPath = socketPath
        source = host ?? AgentTurnStateStore.localSource
        if let host { turns.mirroredHosts.insert(host) }
    }

    /// The app's own acpmux pushed peer `peer`'s link state (`_acpmux/peer_state_changed`:
    /// `connected` only after the handshake), or, with `peer` nil, its watch (re)opened and the
    /// whole peer list may have moved. Only this Mac's own daemon's pushes reach it: a mirrored
    /// acpmux's (`mirroring`) never call it, and a peer's own states never travel over a peer link.
    /// Called once per change (the daemon sends one only when a state changes): keep it O(1).
    public var peerStateChanged: (@MainActor (_ peer: String?, _ state: String?) -> Void)?

    /// Whether this watch mirrors another acpmux than the app's own (it leaves `watching` alone).
    private var isMirror: Bool { source != AgentTurnStateStore.localSource }

    /// Starts the watch (idempotent). `localHost` is this Mac's
    /// `install:<id>`: only its chat tabs read these states.
    public func start(localHost: @autoclosure () -> String?) {
        if !isMirror, turns.localHost == nil { turns.localHost = localHost() }
        if subscription == nil, directoryWatch == nil, reconnect == nil { connect() }
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            reconnect?.cancel()
            gapClear.cancel()
            pageRetry?.cancel()
            subscription?.cancel()
            directoryWatch?.cancel()
        }
    }

    // MARK: Watch

    private func connect() {
        reconnect = nil
        guard FileManager.default.fileExists(atPath: socket) else { return watchForSocket() }
        directoryWatch?.cancel()
        directoryWatch = nil
        watchedDirectory = nil
        logger.info("agent turn states: watching \(self.socket, privacy: .public)")
        let connection = AgentActivityLineConnection(path: socket)
        subscription = connection
        usageRead = ([:], false, 0)
        paging = nil
        pageAsked = nil
        resyncing = false
        // Lines decode on the socket queue; one main-actor batch at a time, never a Task per
        // line (MainActorLineBatch), and a chat's pushes while one waits are its newest alone
        // (`Message.key`). The main actor only sets the states that changed.
        // A reconnect with a cursor follows it: the rows changed while the watch was down. The rows'
        // positions were the last connection's (maybe another daemon run's): this one's replies place them.
        listFollow.reconnected()
        resyncing = listFollow.canFollow
        connection.start(send: Self.watchRequest(listFollow.watchParams), key: Message.key, decode: Message.init(line:)) { [weak self, weak connection] drain in
            guard let self, let connection, subscription === connection else { return }
            let started = ContinuousClock.now
            defer { Self.drained?(drain.values.count, ContinuousClock.now - started) }
            // The lines dropped came after the ones here, but a chat's newest push moves to the
            // batch's end (`Message.key`), maybe past them: a follow starts from before the batch.
            let before = listFollow.cursor
            for message in drain.values { handle(message) }
            if drain.closed { return lost(connection) }
            // Dropped lines leave the states incomplete: the list again on this connection, once.
            if drain.overflowed {
                listFollow.rewind(to: before)
                resync()
            }
        }
    }

    /// The list read again on the open watch after it dropped lines: the states stay on screen
    /// meanwhile, and a read still out covers later drops too. It reconnected instead, which
    /// cleared every state and read the whole list again on each overflow (the app sent 31 MB
    /// list reads about seven times a minute on one Mac, 2026-11-11: "im at 100% cpu rn").
    private func resync() {
        guard let subscription, !resyncing else { return }
        resyncing = true
        paging = nil
        pageAsked = nil
        pageRetry?.cancel()
        pageRetry = nil
        logger.info("agent turn states: lines dropped; reading the list again")
        subscription.send(Self.watchOnlyRequest(listFollow.watchParams))
    }

    /// A page acpmux refused (it paces list reads): asked again after a wait, from where the list
    /// stopped. Without it a refused page left the list unread until the watch reconnected.
    private func retryPage() {
        guard let connection = subscription, pageRetry == nil else { return }
        let cursor = pageAsked
        // task-owner: AgentTurnStateFeed.pageRetry: one wait per refused page; cancelled with the watch.
        pageRetry = Task { [weak self] in
            guard var backoff = self?.pageBackoff else { return }
            // concurrency-allow: Backoff.wait is an async sleep after a refused page, not a blocking wait.
            do { try await backoff.wait(owner: "agent-turn-states.page-retry") } catch { return }
            guard let self, subscription === connection else { return }
            pageBackoff = backoff
            pageRetry = nil
            connection.send(cursor.map(Self.pageRequest(cursor:)) ?? Self.watchOnlyRequest(listFollow.watchParams))
        }
    }

    /// The most pages one usage read follows (`SESSION_PAGE`-sized byte pages: far past any real list).
    static let usagePages = 50

    /// `_acpmux/sessions` with `usage: true` (id 3), from `cursor` on: acpmux reads each chat's
    /// harness records first (one pass at most every 5 s, waited for at most 750 ms) instead of
    /// answering the last pass's numbers, or none when nothing asked since it started. The watch's
    /// own list carries only those, so the hover card's usage row stayed empty or stale. Asked
    /// once each time the watch (re)connects, never on a timer: after it, each chat's turn end
    /// brings its own fresh numbers over `_acpmux/session_changed`.
    static func usageRequest(cursor: String?) -> Data {
        var params: [String: Any] = ["usage": true]
        if let cursor { params["cursor"] = cursor }
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 3, "method": "_acpmux/sessions", "params": params]
        var line = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
        line.append(0x0A)
        return line
    }

    /// One decoded line of the watch (decoded off the main actor).
    nonisolated enum Message: Sendable {
        /// A page of the watch result: every session's state, last message and the muted sessions;
        /// `continued` for a later page of a result too large for one message (id 4).
        case page(AgentWatchPage, continued: Bool = false)
        /// One `_acpmux/session_changed`: the session's new state (nil: none, or purged), last
        /// message and mute, the session that started it (nil for a root, or purged), whether this
        /// acpmux deleted it (``deletesSession(_:)``), and for a session of an acpmux peer, that
        /// peer and whether its row went stale (the peer dropped); nil for a purged one. `peerRow` is
        /// that peer's row of the session, nil when the peer purged it.
        /// `listSeq`: the list position it took (nil from an acpmux that stamps none).
        case change(session: String, state: AgentTurnState?, lastMessage: String?, muted: Bool, title: String?,
                    generatedTitle: String?, detail: AgentChatDetail?, lane: AgentActivityLane?, startedBy: String?,
                    deleted: Bool = false, peer: (name: String, stale: Bool)? = nil, sessionName: String? = nil,
                    peerRow: (name: String, row: AgentPeerRow?)? = nil, listSeq: UInt64? = nil, identity: AgentSessionIdentity? = nil)
        /// A page of the usage read (id 3): each listed chat's usage numbers that acpmux read, and
        /// the cursor of the next page (nil: the last).
        case usage([String: AgentChatDetail], next: String?)
        /// One `_acpmux/peer_state_changed`: peer `peer`'s link is now `state` (connected,
        /// connecting, degraded, reconnecting or offline; a removed peer's last is offline).
        case peerState(peer: String, state: String)
        /// acpmux refused a list page (id 2 or 4): it paces list reads (`list.paced`).
        case pageRefused
        /// acpmux answered a list page (id 2 or 4) with any other error (bad params, a cursor it no
        /// longer knows): asking the same page again fails the same way, so the watch starts over.
        case pageFailed
        /// The `initialize` result (id 1): whether acpmux follows a list cursor.
        case initialized(follows: Bool)
        /// A follow's reply (id 2, ``AgentWatchFollow``).
        case follow(AgentWatchFollow)
        /// `_acpmux/lagged` with no `sessionIds` (acpmux sends `{dropped}`, `server/fanout.rs`;
        /// `{watch: true}` too): acpmux dropped pushes of the watch.
        case lagged

        /// A pending push of a chat (or of a peer's row of it) is replaced by a newer one of the
        /// same: each carries the chat's whole row. A purge is never replaced, nor anything else.
        @Sendable static func key(_ message: Message) -> String? {
            guard case .change(let session, _, _, _, _, _, _, _, _, let deleted, _, _, let peerRow, _, _) = message, !deleted else {
                return nil
            }
            return session + "\u{0}" + (peerRow?.name ?? "")
        }

        init?(line: Data) {
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            let id = (message["id"] as? NSNumber)?.intValue
            if id == 1, let result = message["result"] as? [String: Any] {
                self = .initialized(follows: AgentListFollow.follows(result))
            } else if id == 2, let result = message["result"] as? [String: Any], let follow = AgentWatchFollow(result: result) {
                self = .follow(follow)
            } else if id == 2 || id == 4, let result = message["result"] as? [String: Any] {
                self = .page(AgentWatchPage(result: result), continued: id == 4)
            } else if id == 2 || id == 4, let error = message["error"] {
                let reason = ((error as? [String: Any])?["data"] as? [String: Any])?["reason"] as? String
                self = reason == "list.paced" ? .pageRefused : .pageFailed
            } else if (message["id"] as? NSNumber)?.intValue == 3, let result = message["result"] as? [String: Any] {
                let next = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                self = .usage(AgentChatDetail.details(result).filter(\.value.hasUsage), next: next)
            } else if message["method"] as? String == "_acpmux/session_changed", let params = message["params"] as? [String: Any],
                      let change = AgentTurnStates.change(params) {
                let purged = params["kind"] as? String == "purged"
                let summary = purged ? nil : params["session"] as? [String: Any]
                self = .change(session: change.session, state: change.state, lastMessage: change.lastMessage, muted: change.muted,
                               title: change.title, generatedTitle: change.generatedTitle,
                               detail: (params["session"] as? [String: Any]).flatMap(AgentChatDetail.of(summary:)),
                               lane: summary.flatMap { AgentActivityLane.of(summary: $0, id: change.session) },
                               startedBy: summary.flatMap(AgentTurnStateStore.startedBy(summary:)),
                               deleted: AgentTurnStateFeed.deletesSession(params),
                               peer: (params["peer"] as? String).flatMap { name in
                                   summary.map { (name: name, stale: $0["stale"] as? Bool == true) }
                               }, sessionName: change.sessionName,
                               // Only a purge removes a peer row (that peer's session id left); any other
                               // change of the peer's session is its row, named by the push's `peer`.
                               peerRow: (params["peer"] as? String).flatMap { name -> (name: String, row: AgentPeerRow?)? in
                                   purged ? (name: name, row: nil)
                                       : summary.map { (name: name, row: AgentPeerRow.of(summary: $0, peer: name)) }
                               }, listSeq: AgentWatchPage.listSeq(params["listSeq"]), identity: change.identity)
            } else if message["method"] as? String == "_acpmux/peer_state_changed", let params = message["params"] as? [String: Any],
                      let peer = params["peer"] as? String, !peer.isEmpty, let state = params["state"] as? String {
                self = .peerState(peer: peer, state: state)
            } else if message["method"] as? String == "_acpmux/lagged",
                      (message["params"] as? [String: Any])?["sessionIds"] == nil {
                self = .lagged
            } else {
                return nil
            }
        }

        /// The lane of every session of a watch result (this Mac's and its acpmux peers').
        static func lanes(_ result: [String: Any]) -> [String: AgentActivityLane] {
            var lanes: [String: AgentActivityLane] = [:]
            for summary in (result["sessions"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
                if let lane = AgentActivityLane.of(summary: summary) { lanes[lane.id] = lane }
            }
            return lanes
        }
    }

    /// Lays a whole watch result over the store: every session of this watch is the result's, but the
    /// `keeping` ones, which a push changed while its later pages were read.
    /// `only`: a follow's changed sessions, laid alone over a store that holds the rest.
    private func applyPage(_ page: AgentWatchPage, keeping: Set<String>, keepingPeers: [String: Set<String>],
                           only: Set<String>? = nil) {
        backoff.reset()
        gapClear.cancel()
        if !isMirror, !turns.watching { turns.watching = true }
        turns.replace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                      generatedTitles: page.generatedTitles, sessionNames: page.sessionNames, identities: page.identities,
                      details: page.details, source: source, peers: page.peers, keeping: keeping, keepingPeers: keepingPeers,
                      only: only)
        turns.replaceStartedBy(page.startedBy, source: source, keeping: keeping, only: only)
        storeWhole = true
        if let only {
            for id in only where lanes.lanes[id] != page.lanes[id] { lanes.set(id, page.lanes[id]) }
            return
        }
        // A session's lane is one per id, whichever row pushed it last: a push of this Mac's
        // session or of a peer's row is newer than the page, a purge's missing lane included.
        var lanes = page.lanes
        for id in keeping.union(keepingPeers.keys) { lanes[id] = self.lanes.lanes[id] }
        if self.lanes.lanes != lanes { self.lanes.lanes = lanes }
    }

    func handle(_ message: Message) {
        switch message {
        case .page(let page, let continued):
            if continued {
                guard paging != nil else { return }
                paging?.page.merge(page)
            } else {
                paging = (page, [], [:], [], [])
            }
            guard var held = paging else { return }
            // The rest of a list too large for one message: ask for its next page (a cursor
            // given twice, or past the cap, ends it with what came).
            if let next = held.page.next, held.cursors.count < Self.watchPages, held.cursors.insert(next).inserted {
                paging = held
                pageAsked = next
                subscription?.send(Self.pageRequest(cursor: next))
                return
            }
            paging = nil
            pageAsked = nil
            pageBackoff.reset()
            // A whole list (a first, a reset, or an older acpmux's): the cursor starts at its
            // position, and the list held for a follow is it with the pushes since laid over it.
            listFollow.listed(seq: held.page.listSeq, epoch: held.page.listEpoch)
            if listFollow.cursor != nil {
                var whole = held.page
                for notice in held.notices { Self.hold(notice, in: &whole) }
                whole.addUsage(usageRead.numbers)
                self.held = whole
            } else {
                self.held = nil
            }
            applyPage(held.page, keeping: held.changed, keepingPeers: held.changedPeers)
            listRead()
        case .follow(let reply):
            // Only a watch with a cursor is answered so, and the list it follows is held; without
            // it, the whole list again.
            guard var whole = held else {
                listFollow.listed(seq: nil, epoch: nil)
                resyncing = false
                return resync()
            }
            held = nil // one copy while it changes
            whole.lay(reply)
            held = whole
            listFollow.followed(reply)
            let changed = storeWhole ? Set(reply.rows.map(\.session)).union(reply.gone.map(\.session)) : nil
            applyPage(whole, keeping: [], keepingPeers: [:], only: changed)
            if reply.more {
                // Cut at a page's size: the rest from where it stopped.
                subscription?.send(Self.watchOnlyRequest(listFollow.watchParams))
                return
            }
            listRead()
        case .initialized(let follows):
            listFollow.follows = follows
        case .lagged:
            // acpmux dropped pushes of the watch: an acpmux that follows a cursor answers the rows
            // changed since the last applied. An older one's lag is left as before.
            if listFollow.canFollow { resync() }
        case .change(let session, let state, let lastMessage, let muted, let title, let generatedTitle, let detail, let lane,
                     let startedBy, let deleted, let peer, let sessionName, let peerRow, let listSeq, let identity):
            // A push older than the row held (a reply built after it) changes nothing.
            guard listFollow.admits(AgentListRow(session: session, peer: peerRow?.name), listSeq: listSeq) else { return }
            if paging != nil {
                paging?.notices.append(message)
            } else if var whole = held {
                held = nil // one copy while it changes
                Self.hold(message, in: &whole)
                held = whole
            }
            if let peerRow { paging?.changedPeers[session, default: []].insert(peerRow.name) } else { paging?.changed.insert(session) }
            // Most records leave the indicator as it was: the store writes (and redraws) only what differs.
            // A peer's push writes only that peer's row of the session id (its purge removes the row): never
            // this Mac's state of the id (design audit 2026-11-18 finding 7).
            turns.apply(session: session, sessionName: sessionName, state: state, lastMessage: lastMessage, muted: muted, title: title,
                        generatedTitle: generatedTitle, identity: identity, detail: detail, source: source, peer: peerRow?.row, peerName: peerRow?.name)
            // A purge that leaves the record blank drops it.
            if let peerRow, peerRow.row == nil { turns.removePeerRow(peerRow.name, session: session) }
            turns.setStartedBy(startedBy, session: session, source: source)
            if lanes.lanes[session] != lane { lanes.set(session, lane) }
            if deleted { turns.sessionEnded(session) } // the chat is gone: its record goes too
            if deleted, !isMirror { Self.purged?(session) }
            if let peer, !isMirror { peerSessionChanged?(peer.name, peer.stale) }
        case .usage(let numbers, let next):
            usageRead.numbers.merge(numbers) { $1 }
            usageRead.pages += 1
            if usageRead.paged {
                turns.applyUsage(numbers, source: source)
                held?.addUsage(numbers)
            }
            if let next, usageRead.pages < Self.usagePages { subscription?.send(Self.usageRequest(cursor: next)) }
        case .peerState(let peer, let state):
            if !isMirror { peerStateChanged?(peer, state) }
        case .pageRefused:
            retryPage()
        case .pageFailed:
            // A fresh watch from the list's start: the cursor and list held may be what it refused.
            guard let connection = subscription else { return }
            logger.info("agent turn states: a list page failed; reconnecting")
            listFollow = AgentListFollow()
            held = nil
            connection.cancel()
            lost(connection)
        }
    }

    /// The list is whole on this connection (a page's last, or a follow's): the lanes are live, the
    /// peer list is read again, and a usage read that answered first lays its numbers over it.
    private func listRead() {
        resyncing = false
        if !self.lanes.live { self.lanes.live = true }
        // A fresh page (the first, or after a reconnect): the peer list is read again.
        if !isMirror { peerStateChanged?(nil, nil) }
        // A usage read that answered first: its numbers are newer than the page's.
        usageRead.paged = true
        if !usageRead.numbers.isEmpty { turns.applyUsage(usageRead.numbers, source: source) }
    }

    /// Lays push `message` over `page`, the list held for a follow, as the store takes it.
    static func hold(_ message: Message, in page: inout AgentWatchPage) {
        guard case .change(let session, let state, let lastMessage, let muted, let title, let generatedTitle, let detail, let lane,
                           let startedBy, _, _, let sessionName, let peerRow, _, let identity) = message else { return }
        // A peer's row keeps this Mac's state of the id as it is, as the store does.
        page.setSession(session, state: peerRow == nil ? state : page.states[session], lastMessage: lastMessage, muted: muted, title: title,
                        generatedTitle: generatedTitle, sessionName: sessionName, identity: identity, detail: detail, lane: lane,
                        startedBy: startedBy)
        if let peerRow { page.setPeerRow(session, peer: peerRow.name, row: peerRow.row) }
    }

    private func lost(_ connection: AgentActivityLineConnection) {
        guard subscription === connection else { return }
        subscription = nil
        paging = nil
        pageAsked = nil
        resyncing = false
        pageRetry?.cancel()
        pageRetry = nil
        // A daemon handover (an update, `cmux app try`, `cmux live --rust`) closes the watch and the
        // next acpmux answers within a second or two with the same chats: the sidebar holds what it
        // shows through that gap (Leo, 2026-11-22: "no shift, no anything, just... ok now it
        // changed"), and the reconnect's page or follow lays the newest states over it
        // (`applyPage`). Only a watch still closed past ``gapHold`` knows nothing: then its working
        // dots and lanes go. The cursor and the list held stay (`listFollow`, `held`) either way.
        storeWhole = false
        logger.info("agent turn states: watch closed")
        gapClear.schedule(after: gapHold) { @MainActor [weak self] in self?.clearAfterGap() }
        reconnect?.cancel()
        reconnect = Task { [weak self] in
            guard var backoff = self?.backoff else { return }
            // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
            do { try await backoff.wait(owner: "agent-turn-states.reconnect") } catch { return }
            self?.backoff = backoff
            self?.connect()
        }
    }

    /// The watch stayed closed past ``gapHold``: it knows nothing, so no stale working dots until
    /// it reconnects. Titles stay: a tab keeps reading as its chat while the watch reconnects.
    private func clearAfterGap() {
        if !isMirror { turns.watching = false }
        turns.clearLive(source: source)
        lanes.live = false // first: the store keeps the sessions it listed for the gap (`AgentLaneStore.beforeGap`)
        lanes.lanes = [:]
        logger.info("agent turn states: watch still closed after \(String(describing: self.gapHold), privacy: .public); states cleared")
    }

    /// Waits for the socket to appear: watches the nearest directory on its
    /// path that exists (the daemon's home, else the folder it will be made
    /// in) and connects on each change there. An event, not a poll.
    private func watchForSocket() {
        var directory = (socket as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: directory), directory != "/" {
            directory = (directory as NSString).deletingLastPathComponent
        }
        guard directory != watchedDirectory else { return }
        logger.info("agent turn states: waiting for the socket in \(directory, privacy: .public)")
        directoryWatch?.cancel()
        directoryWatch = nil
        let fd = open(directory, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.connect() }
        }
        source.setCancelHandler { close(fd) }
        directoryWatch = source
        watchedDirectory = directory
        source.resume()
    }
}
