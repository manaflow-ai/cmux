#if os(iOS)
import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "live")

/// The links: one per Mac (`MacSession`), each served on its own. Everything
/// a link opens (workspaces, chats, Feed, terminals, files, uploads, pairing)
/// belongs to its Mac, so a second Mac's link never touches the first's.
extension LiveCoordinator {
    // MARK: Session wiring

    /// Connects a new Mac session to the coordinator.
    func wire(_ session: MacSession) {
        session.link.onSignal = { [weak self, weak session] signal in
            guard let self, let session, !session.macID.isEmpty else { return }
            switch signal {
            case .phase(let phase):
                self.incidents.link(macID: session.macID, name: session.name, Self.incidentState(phase), path: Self.ledgerPath(phase))
                // A dial starts: the phone must be listening when its Mac comes back (``PresenceListener/dialing()``).
                if case .connecting = phase { self.linkDialStarted() }
            case .dropped(let reason):
                self.incidents.dropped(macID: session.macID, reason: reason)
            case .dialFailed(let reason, let code):
                self.incidents.dialFailed(macID: session.macID, reason: reason, code: code)
            case .kept:
                self.linkKept(session)
            case .standbyEnded:
                self.refocusIfFocusedLinkLost(session)
            }
        }
        session.link.endpoint = { [weak self] macID in
            guard let self, let teamID = self.registeredTeamID else { return nil }
            return LinkEndpoint(baseURL: self.api.baseURL, teamID: teamID, deviceID: self.identity.link, macDeviceID: macID)
        }
        session.link.onLink = { [weak self, weak session] link in
            guard let self, let session else { return }
            self.linkChanged(session, link)
        }
        // Right after each dial, off the main actor: open `auth` then `daemon`
        // (in that order: a Mac that pairs serves channels opened behind
        // `auth`) and send the workspace setup batch.
        let pairing = pairing
        let deviceID = identity.link
        let deviceName = deviceName
        let macID = session.macID
        let pagesRecord = pagesRecord
        session.link.prepare = { link, _ in
            await Self.prepareLink(link, pairing: pairing, macID: macID, deviceID: deviceID, deviceName: deviceName,
                                   pagesRecord: pagesRecord)
        }
        session.feed.place = { [weak session] sessionID in session?.place(sessionID: sessionID) }
        session.terminalFeed.request = { [weak session] command, params, connection in
            // Never another connection's (or another Mac's) channel.
            guard let session, session.workspaces.connectionSerial == connection, let client = session.workspaces.daemon else {
                throw LinkError(code: "no-link", message: "Not connected to the Mac")
            }
            var fields: [String: Any] = [:]
            for (key, value) in params { fields[key] = value }
            return try await client.request(command, params: fields,
                                            deadline: session.terminalFeed.requestDeadline,
                                            clock: session.terminalFeed.clock)
        }
        session.terminalFeed.type = { [weak session] surface, bytes, connection in
            guard let session, session.workspaces.connectionSerial == connection, let client = session.workspaces.daemon else {
                throw LinkError(code: "no-link", message: "Not connected to the Mac")
            }
            _ = try WorkspaceSync.check(try await client.request("send", params: ["surface": surface, "bytes": bytes.base64EncodedString()]))
        }
        session.workspaces.onErrorChanged = { [weak self, weak session] in
            guard let self, let session else { return }
            self.updateDiagnostics(session)
        }
        // The list's channel lost under a link that stays up (`workspacesChannelLost`).
        session.workspaces.onChannelLost = { [weak self, weak session] owner in
            guard let self, let session else { return }
            self.workspacesChannelLost(session, lostOn: owner)
        }
        session.workspaces.onTree = { [weak self, weak session] tree in
            guard let self, let session else { return }
            // Only the bound line's answers draw the list: a tree published for a line already
            // replaced (a new try's setup under way, or none bound) would mark the list live with
            // no channel under it, and a rebind held that never was.
            guard session.workspaces.isBound else { return }
            session.daemonError = nil
            self.store.setMacStarting(nil, macID: session.macID)
            // A list a rebind brings back is held from this step, the one that marks it live, so a
            // loss in any later step is judged by this return (`workspacesChannelLost`). The rebind's
            // loop sees the return a few steps later (its try runs in its own task); a stamp taken
            // there left a loss in between judged by an older return, or by none.
            if session.workspacesRebind != nil, self.store.macData[session.macID]?.source != .live {
                session.workspacesRebindHeldSince = self.instants.now()
            }
            self.apply(tree, session: session)
            self.updateDiagnostics(session)
        }
        // A long list's first pages, while the rest are read: drawn only for a Mac the phone shows
        // nothing of (no launch snapshot, no earlier list), so its list starts after one page and
        // grows downward; a Mac with rows on screen keeps them until its whole list is read. Only
        // the rows and the Mac's data state: the tree's other consumers (the Feed's open tabs,
        // which a part of the tree would close, chats, browser tabs) wait for the whole tree.
        // The line is still setting up when its setup's own pages come (`WorkspaceSync.firstList`).
        session.workspaces.onFirstRows = { [weak self, weak session] part in
            guard let self, let session, self.sessions[session.macID] === session, session.workspaces.daemon != nil,
                  !part.workspaces.isEmpty else { return }
            let macID = session.macID
            let held = self.store.workspaces.reduce(0) { $1.macID == macID ? $0 + 1 : $0 }
            if session.showsFirstRows {
                // A read that failed midway starts again at its first page: the list never loses
                // rows it shows to a shorter part.
                guard part.workspaces.count > held else { return }
            } else {
                guard held == 0 else { return }
                session.showsFirstRows = true
            }
            // The Mac's data is live from here: a line that goes says so (`closeSession`).
            session.fedData = true
            if session.workspacesRebind != nil, self.store.macData[macID]?.source != .live {
                session.workspacesRebindHeldSince = self.instants.now()
            }
            session.daemonError = nil
            self.store.replaceWorkspaces(macID: macID, with: part.workspaces)
            self.store.handleMacData(.received(count: part.workspaces.count), macID: macID)
            // Part of the list: it says "Updating…" until whole, and a read that stops here is
            // watched by the list's bound (whichever path read it: a bind, a try, a refresh), never
            // left as if it were the list.
            self.noteListReading(session, true)
            self.store.setMacListPartial(true, macID: macID)
            // (Re-armed: a part is progress, so the silence window starts again here.)
            if let link = session.currentLink, session.servedLink === link {
                self.armWorkspacesDeadline(session, link)
            }
            ConnectTimeline.shared.mark("workspaces_first_rows", detail: "\(part.workspaces.count) workspaces")
        }
        session.workspaces.movesFast = { [weak self] in
            self?.store.listMotion.holdsTrees(now: ProcessInfo.processInfo.systemUptime) ?? false
        }
        session.workspaces.onRows = { [weak self, weak session] tree, ids, agentChanged in
            guard let self, let session, self.sessions[session.macID] === session else { return }
            session.tree = tree
            let rows = session.workspaces.changedRows(in: tree, ids: ids)
            self.store.updateWorkspaces(macID: session.macID, rows: rows, keepingPlaces: session.workspaces.rowsAheadOfTree)
            // A tab closed inside a workspace: its Feed rows go. Only the changed rows' tabs are
            // read (a busy Mac changes rows many times a second; the whole tree's tabs were built
            // and compared each time). A changed row that is not among the listed ones (a home
            // workspace), or a Mac whose tabs were never set, takes the whole tree's.
            var tabs: [String: Set<String>] = [:]
            for row in rows { tabs[row.id, default: []].formUnion(row.tabStubs.lazy.map(\.id)) }
            if tabs.count != ids.count || !self.feedStore.updateOpenTabs(tabs, macID: session.macID) {
                self.feedStore.setOpenTabs(FeedOpenTabs(tree: tree), macID: session.macID)
            }
            if agentChanged {
                session.terminalFeed.treeChanged(tree, macID: session.macID,
                                                connection: session.workspaces.connectionSerial, changedWorkspaceIDs: ids,
                                                changedRows: session.workspaces.publishedRows?.all)
            } else {
                session.terminalFeed.updateTreeMetadata(tree)
            }
            self.scheduleSnapshotSave(paced: true)
        }
        session.terminalFeed.send = { [weak session] surface, text, expectForeground, agentSession, connection in
            guard let agentSession else { throw LinkError(code: "no-session", message: "The agent session is not known") }
            // A Feed reply into a terminal agent: this connection's channel only, pasted and
            // submitted in one write, only while that program is still the terminal's foreground
            // one and its agent waits at its prompt in that session (the daemon checks both).
            guard let session, session.workspaces.connectionSerial == connection, let client = session.workspaces.daemon else {
                throw LinkError(code: "no-link", message: "Not connected to the Mac")
            }
            let expectAgent: [String: Any] = ["session": agentSession]
            return try await client.request("send", params: [
                "surface": surface, "text": text, "paste": true, "submit": true,
                "expect_foreground": expectForeground, "expect_agent": expectAgent,
            ])
        }
        session.workspaces.onNotification = { [weak session] post in session?.terminalFeed.notificationPosted(post) }
        // The Mac closed a tab or workspace: noted before the list without it, so a screen on it
        // lands at once and says so (`ClosedLedger`), where a list merely missing it is held.
        session.workspaces.onClosed = { [weak self, weak session] closes, exited in
            guard let self, let session, self.sessions[session.macID] === session else { return }
            self.store.noteClosed(macID: session.macID, tabs: closes.tabs, workspaces: closes.workspaces, exited: exited)
        }
        // cmux on the Mac is still starting (the cold Mac app, T16): the list says so and waits.
        session.workspaces.onMacStarting = { [weak self, weak session] starting in
            guard let self, let session else { return }
            self.macStarting(session, starting)
        }
        let outputMac = session.macID
        session.workspaces.onTerminalOutput = { [weak self] tab in self?.onTerminalOutput?(tab, outputMac) }
        session.acpmux.onWatchEvent = { [weak self, weak session] event in
            guard let session else { return }
            session.feed.handle(event, sessions: session.acpmux.sessions)
            // The rows are mapped once a display frame, however many watch events the frame
            // brought (each event mapped every chat on the main actor).
            session.schedulePendingSync()
            // The agents channel answered: what failed on an earlier one is over, however the
            // channel came back (I62: a reopened channel was ready while the old error still showed).
            if case .sessionsLoaded = event, session.acpmux.isReady, session.chatsError != nil {
                session.chatsError = nil
                self?.phaseChanged(session)
            }
        }
        session.creation.capabilities = { [weak self] mac in self?.store.macCapabilities[mac] }
        observe(session)
    }

    private func observe(_ session: MacSession) {
        withObservationTracking {
            _ = session.link.phase
            _ = session.link.media
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.sessions[session.macID] === session else { return }
                self.phaseChanged(session)
                self.observe(session)
            }
        }
    }

    /// The session for a Mac id, when it has one.
    func session(macID: String?) -> MacSession? {
        macID.flatMap { sessions[$0] }
    }

    /// The terminal agents' Feed of the Mac `macID` (a Feed item's own Mac; never another's).
    public func terminalFeed(macID: String?) -> TerminalFeed? {
        session(macID: macID)?.terminalFeed
    }

    /// The session of the Mac that shows `tabID`: `macID` when given, else the
    /// focused Mac, else any Mac whose tree lists the tab (tab ids repeat across Macs).
    func session(tabID: String, macID: String?) -> MacSession? {
        if let macID { return sessions[macID] }
        if focused.tree?.surfaces[tabID] != nil || focused.tree?.agentTabs[tabID] != nil { return focused }
        return sessions.values.first { $0.tree?.surfaces[tabID] != nil }
    }

    // MARK: Link

    func linkChanged(_ session: MacSession, _ link: (any MacLink)?) {
        for relay in session.cloudChats.values { relay.disconnect() }
        #if DEBUG
        if let link { runNetworkProbeIfAsked(link) }
        #endif
        session.acpmux.macLink = nil
        session.currentLink = link
        session.servedLink = nil
        session.pairingGate = nil
        // A new link pairs from the start: the old link's retry ends, the backoff starts over.
        session.pairingRetry?.cancel()
        session.pairingRetry = nil
        session.pairingRetries = 0
        // The old link's rebind ends with it: a loss on the new link starts its own (review M2:
        // the old loop, still stored, turned the new link's loss away and then ended).
        endWorkspacesRebind(session)
        // So does a refusal said for it, and its retry: the new link's host answers for itself.
        workspacesRefusalEnded(session)
        resetWorkspacesRebindTries(session)
        session.workspacesLost = false
        session.workspacesAwaitLinkDrop = false
        session.workspacesNoPathSince = nil
        session.acpmux.approver = nil
        session.chatsError = nil
        session.daemonError = nil
        // Pairing belongs to one link (review M1): a banner for another Mac, or a
        // stale "waiting" that holds back the workspaces deadline, never carries over.
        setPairing(.idle, for: session)
        let macID = session.macID
        guard let link else {
            Task {
                await session.workspaces.unbind()
                await session.acpmux.bind(nil)
            }
            // The link dropped: what is sent meanwhile waits in Chief's outbox for the next one.
            if chiefMacID == macID { chiefOffline(waitsForLink: true) }
            ChiefComputer.shared.macChanged()
            return
        }
        if let prepared = session.link.takePrepared(for: link) as? PreparedLink {
            // The dial already opened `auth` and `daemon`: serve now, in this turn.
            ConnectTimeline.shared.mark("link_served")
            let passed = startServing(session, link, auth: prepared.auth, daemon: prepared.daemon)
            Task { [weak self] in await self?.finishServing(session, link, passed: passed) }
            return
        }
        Task { [weak self] in await self?.serve(session, link) }
    }

    /// What the dial step opened on a link before handing it over
    /// (`LinkController.prepare`): no main-actor turn per channel.
    struct PreparedLink: Sendable {
        let auth: Result<LinkPairing.Opened, LinkError>?
        let daemon: Result<WorkspaceSync.Prepared, LinkError>
    }

    nonisolated static func prepareLink(_ link: any MacLink, pairing: LinkPairing?, macID: String? = nil, deviceID: String,
                                        deviceName: String, pagesRecord: WorkspacePagesRecord = .standard) async -> PreparedLink {
        let auth = await pairing?.open(link: link, macID: macID)
        ConnectTimeline.shared.mark("pairing_opened")
        do {
            let args = WorkspaceSync.channelArgs()
            let channel = try await link.openChannel(service: "daemon", args: args)
            ConnectTimeline.shared.mark("daemon_channel_open")
            let pages = macID.map { WorkspaceSync.listsFirstPage($0, in: pagesRecord) } ?? false
            let known = macID.map { WorkspaceSync.pagedBefore($0, in: pagesRecord) } ?? false
            return PreparedLink(auth: auth, daemon: .success(await WorkspaceSync.prepare(channel, deviceID: deviceID, deviceName: deviceName,
                                                                                        pages: pages, known: known,
                                                                                        since: macID.flatMap(WorkspaceSync.heldCursor),
                                                                                        snapshot: macID.map { WorkspaceSync.snapshotsFirstPage($0, in: pagesRecord) } ?? false,
                                                                                        compressed: !args.isEmpty)))
        } catch {
            return PreparedLink(auth: auth, daemon: .failure(error as? LinkError ?? LinkError(code: "daemon", message: LinkController.reason(error))))
        }
    }

    /// Pairs `link` and serves its channels. Runs again on the same link from
    /// Retry after the Mac refused or nobody answered (review M2).
    private func serve(_ session: MacSession, _ link: any MacLink) async {
        // Pairing first: a Mac that pairs serves a channel only after `auth`, and holds the
        // ones opened behind it until it passes. Workspaces, the chats and the Feed open
        // right behind it, without waiting for each other (an open costs no round trip).
        ConnectTimeline.shared.mark("link_served")
        // A refusal said for the last link (or before pairing again) is over: this one binds the list afresh.
        workspacesRefusalEnded(session)
        let auth = await openPairing(link, macID: session.macID)
        guard let passed = startServing(session, link, auth: auth, daemon: nil) else { return }
        await finishServing(session, link, passed: passed)
    }

    /// Serves `link` from this turn: workspaces bind, the version check and
    /// pairing start. Nil (and `auth` closed) when the link moved on.
    private func startServing(_ session: MacSession, _ link: any MacLink, auth: Result<LinkPairing.Opened, LinkError>?,
                              daemon: Result<WorkspaceSync.Prepared, LinkError>?) -> Task<Bool, Never>? {
        guard session.currentLink === link, sessions[session.macID] === session else {
            if case .success(let opened)? = auth { Task { await opened.close() } }
            if case .success(let prepared)? = daemon { Task { await prepared.client.close() } }
            return nil
        }
        session.servedLink = link
        session.acpmux.macLink = link
        bindWorkspaces(session, link, prepared: daemon)
        Task { [weak self] in await self?.checkVersion(session, link) }
        let passed = startPairing(session, link, auth: auth)
        session.pairingGate = (link, passed)
        return passed
    }

    private func finishServing(_ session: MacSession, _ link: any MacLink, passed: Task<Bool, Never>?) async {
        guard let passed else { return }
        let macID = session.macID
        // The chats' channel opens now, behind `auth`: the Mac holds it until the pairing passes,
        // so `initialize` and the first page of chats ride beside the pairing's last round trip
        // instead of after it (ask-48f698fc26). The hub applies nothing before `passed`.
        // Open the chat channel in parallel, but do not let it mark the hub ready until the
        // relay cold open has had a chance to serve the cached first frame. If the channel
        // wins the pairing race, `relayColdOpen` sees `isReady` and returns without a cache read.
        #if canImport(CmuxMobileLinkFFI)
        let coldOpen = Task { [weak self] in
            guard await passed.value else { return }
            await self?.relayColdOpen(session, on: link)
        }
        #else
        let coldOpen = Task { () }
        #endif
        let chats = Task { [weak self] in
            await self?.bindChats(session, link, passed: passed, beforeReady: coldOpen)
        }
        guard await passed.value else {
            // Nothing on this link is served now: terminals, files and uploads say
            // "not connected" instead of `unpaired`, and Retry pairs again.
            if session.currentLink === link {
                session.servedLink = nil
                session.acpmux.macLink = nil
            }
            return
        }
        guard session.currentLink === link, sessions[macID] === session else { return }
#if canImport(CmuxMobileLinkFFI)
        // Pairing writes the Mac's trusted push identity. The bind gate above keeps the live
        // hub from becoming ready until this cache request has completed.
        await coldOpen.value
#endif
        guard session.currentLink === link, sessions[macID] === session else { return }
        // Served: allowed, also by a Mac that predates pairing or a phone without keys.
        if macAccess[macID] != .allowed { macAccess[macID] = .allowed }
        PhoneSurfaceLatency.linkServed(link)  // samples of the feature surfaces are tagged with how this link travels
        for relay in session.cloudChats.values { relay.bind(link) }
        #if DEBUG
        UploadProbe.start(on: link, macName: session.name)  // the pair-e2e rig's upload leg; inert without its launch argument
        #endif
        // The workspaces deadline waited while the Mac asked its person: start it again.
        if !listWhole(session) { armWorkspacesDeadline(session, link) }
        // Terminal tabs attach lazily (`terminalSession(tabID:)`), each on its
        // own `daemon` channel of this link; open ones reattach now. Input-lane
        // channels may ride another stream, so they wait for pairing here.
        // Only this Mac's terminals are its session's (PR #22555 review: another Mac's
        // would resolve their ids here, get terminal_not_found and end for good).
        session.terminals.removeAll { $0.session == nil }
        let tree = session.workspaces.tree
        for terminal in session.terminals {
            guard let terminalSession = terminal.session,
                  DaemonTerminalSession.shouldReattach(surface: terminalSession.surface, terminalID: terminalSession.terminalID,
                                                       tabResourceID: terminalSession.tabResourceID, tree: tree)
            else { continue }
            terminalSession.reconnect()
        }
        // Streamed browser tabs that dropped open again on the focused Mac's link.
        StreamedBrowserDirectory.shared.linkChanged(macID: session.macID)
        // The Mac app's own Feed requests, for as long as this link lives (#33818). Asked only
        // while the Feed shows (FeedGate): they show nowhere else.
        if feedEnabled {
            let needsYou = session.needsYou
            Task { await needsYou.read(on: link, macID: macID) }
        }
        // The Mac's theme and wallpaper, for as long as this link lives (ask-87d30da8e5).
        let appearance = self.appearance
        Task { await appearance.read(on: link, macID: macID) }
        await chats.value
        guard session.currentLink === link else { return }
        // A failed chat channel is shown, not only logged.
        session.chatsError = session.acpmux.isReady ? nil : (session.acpmux.lastError ?? "chats are unavailable")
        phaseChanged(session)
        if session.macID == chiefHome() { await startChief(link, on: session) }
    }

    /// Opens `link`'s `acpmux` channel and binds the chats to it, gated on `passed`.
    private func bindChats(_ session: MacSession, _ link: any MacLink, passed: Task<Bool, Never>,
                           beforeReady: Task<Void, Never>) async {
        // This link binds its own channel: a recovery left from the last one stops.
        session.agentsKeeper.stop()
        do {
            // The open chats get a connection of their own on the chat lane; a link without
            // the lane gives the one ordinary channel itself.
            let channel = try await link.openChatsChannel(args: AcpmuxConnection.channelArgs)
            // The link closed while the channel opened: nothing more on it.
            guard session.currentLink === link else {
                await channel.close(code: "eof", reason: "link replaced")
                return
            }
            await session.acpmux.bind(channel, until: {
                guard await passed.value else { return false }
                await beforeReady.value
                guard session.currentLink === link, sessions[session.macID] === session else { return false }
                return true
            })
            if session.acpmux.isReady { feedStore.syncState = .live }
        } catch {
            log.error("acpmux channel: \(String(describing: error), privacy: .public)")
        }
    }

    /// `session`'s link once its pairing passed, for channels that may overtake
    /// `auth` (the input lane rides another stream).
    func pairedLink(_ session: MacSession) async throws -> any MacLink {
        guard let link = session.servedLink else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
        if let gate = session.pairingGate, gate.link === link, !(await gate.passed.value) {
            throw LinkError(code: "unpaired", message: "This \(CmuxMobileDevice.name) is not paired with the Mac")
        }
        guard let current = session.servedLink, current === link else {
            throw LinkError(code: "no-link", message: "Not connected to the Mac")
        }
        return link
    }

    /// The focused Mac's link, for streamed browser tabs (`browser` service).
    public func browserLink() async -> (any BrowserStreamOpening)? {
        focused.servedLink as? any BrowserStreamOpening
    }

    /// A Mac's own link, for its streamed browser tabs (never another Mac's).
    /// An HTML file on a Mac (a browser tab's `file:///…/report.html`) for a tab this
    /// iPhone shows itself: read over that Mac's link (`file-preview`; the Mac confines it
    /// to its workspace roots), as Files and Links previews read files.
    public func macHTMLPage(_ url: URL, macID: String?) async throws -> String {
        let owner = macID.flatMap { sessions[$0] } ?? focused
        let source = LinkFileArtifactSource(macName: owner.name, baseDirectory: nil) { [weak owner] in
            await owner?.servedLink
        }
        let artifact = TerminalArtifact(reference: url.path(percentEncoded: false), kind: .html)
        switch try await source.load(artifact) {
        case .text(let html): return html
        default: throw ArtifactUnavailable("\(url.lastPathComponent) is too large or isn't text.")
        }
    }

    public func browserLink(macID: String) async -> (any BrowserStreamOpening)? {
        openSurface(macID: macID)
        return sessions[macID]?.servedLink as? any BrowserStreamOpening
    }

    /// Opens the `daemon` channel and loads the workspaces; a failure or a
    /// Mac that never answers shows as a failure with Retry.
    func bindWorkspaces(_ session: MacSession, _ link: any MacLink, prepared: Result<WorkspaceSync.Prepared, LinkError>? = nil) {
        // A bind of its own (a link served, Retry) ends a rebind: one bind at a time, and Retry's
        // answer is said at once. A loss of this bind's channel starts a rebind again.
        endWorkspacesRebind(session)
        resetWorkspacesRebindTries(session)
        session.workspacesLost = false
        session.workspacesAwaitLinkDrop = false
        session.workspacesNoPathSince = nil
        startWorkspacesBind(session, link)
        Task { [weak self] in await self?.loadWorkspaces(session, link, prepared: prepared) }
    }

    private func startWorkspacesBind(_ session: MacSession, _ link: any MacLink) {
        session.daemonError = nil
        // A new bind: the Mac says again if cmux on it is still starting.
        store.setMacStarting(nil, macID: session.macID)
        updateDiagnostics(session)
        armWorkspacesDeadline(session, link)
    }

    private func loadWorkspaces(_ session: MacSession, _ link: any MacLink, prepared: Result<WorkspaceSync.Prepared, LinkError>?) async {
        let macID = session.macID
        // While a rebind owns this link's list (one of its tries, or a bind whose channel was lost in
        // its setup and so started one), a failure is the rebind's to say, after its last try
        // (review L4: a first failed open said "cmux not answering" through the whole redial). A try
        // the list's deadline ended (cancelled) says nothing either, even after its rebind ended.
        func rebinding() -> Bool { session.workspacesRebind?.link === link || Task.isCancelled }
        session.workspacesLoadsInFlight += 1
        defer { session.workspacesLoadsInFlight -= 1 }
        if session.currentLink === link { noteListReading(session, true) }
        do {
            let cached = store.workspaces.filter { $0.macID == macID }
            if let prepared {
                let ready = try prepared.get()
                guard session.currentLink === link, !Task.isCancelled else {
                    await ready.client.close()
                    return
                }
                await session.workspaces.bind(ready, macID: macID, cached: cached, owner: link)
            } else {
                let daemon = try await link.openChannel(service: "daemon", args: WorkspaceSync.channelArgs())
                ConnectTimeline.shared.mark("daemon_channel_open")
                // The link moved on, or this bind was ended (Retry, a new link), while the channel
                // opened: it never binds over the list's current channel (review M2).
                guard session.currentLink === link, !Task.isCancelled else {
                    await daemon.close(code: "eof", reason: "link replaced")
                    return
                }
                await session.workspaces.bind(daemon, macID: macID, cached: cached, owner: link)
            }
            // The Mac's host took the channel: a refusal said for this list is over.
            if session.workspaces.daemon != nil, session.currentLink === link { workspacesRefusalEnded(session) }
            // The Mac's host refused the channel in its setup: the loss said it (`workspacesChannelLost`).
            if session.workspaces.daemon == nil, store.macWorkspacesRefusal[macID] != nil,
               session.workspaces.lostTo.flatMap({ MacWorkspacesRefusal(code: $0.code) }) != nil { return }
            if rebinding() { return }
            // The link may have moved on (closed, or this Mac was removed).
            if let error = session.workspaces.lastError, session.currentLink === link, !listLive(session) {
                // A paged read that got part of the way (a page stalled on a slow relay) goes on from
                // where it stopped on a fresh channel, through the rebind, instead of saying Offline
                // over rows that never come.
                if await resumeWorkspaces(session, link) { return }
                failWorkspaces(session, error)
            }
        } catch {
            log.error("daemon channel: \(String(describing: error), privacy: .public)")
            // An open the Mac's host refused (any code but the transport's own) is the Mac answering:
            // the rebind counts that try even when the link says no route (`rebindWorkspaces`).
            if let error = error as? LinkError, !Self.transportFailureCodes.contains(error.code) {
                session.workspacesTryHeard = true
            }
            // The Mac's host refused the channel (`unpaired`, `unavailable`) on a link that is up: said as what it
            // is, never as a plain failure under a "Connected" header (`LiveCoordinator+WorkspacesRefusal.swift`).
            if !Task.isCancelled, workspacesRefused(session, link, error) { return }
            // As after a bind: a list already live on a channel is not failed by one more open that did not.
            if session.currentLink === link, !rebinding(), !listLive(session) {
                failWorkspaces(session, LinkController.reason(error))
            }
        }
    }

    /// Whether this Mac's list is live on a channel: the store reads live and a line is bound. A list
    /// can read live with none under it (review L1 of #71359): a standby link's line publishes a tree
    /// while a redial is under way, the redial wins, the new link's first open fails, and then the
    /// standby's line goes. Its loss is the old link's, so nothing rebinds the list. Edits stay off,
    /// and Retry only probes the link. So the bind's failure, its deadline and Retry count the list
    /// live only while a line is bound.
    ///
    /// Live means the whole list: a Mac the phone held nothing of reads live from a long list's
    /// first page (`onFirstRows`), and a list that stopped after 64 of 1,492 rows is not live, so its
    /// deadline, a failed bind's resume and the rebind still see it as coming (review B1 at 6832b5ac).
    private func listLive(_ session: MacSession) -> Bool {
        listWhole(session) && session.workspaces.daemon != nil
    }

    /// Says whether `session`'s list is being read: "Updating…" while it is and the list is not whole
    /// (``AppStore/macListReading``). Set by each bind and try; cleared once whole, on a failure said,
    /// when the tries give up, and when the link goes down.
    func noteListReading(_ session: MacSession, _ reading: Bool) {
        guard sessions[session.macID] === session || !reading else { return }
        store.setMacListReading(reading && !listWhole(session), macID: session.macID)
    }

    /// The store reads this Mac's list live and it is the whole list, not a long list's first pages.
    private func listWhole(_ session: MacSession) -> Bool {
        store.macData[session.macID]?.source == .live && !session.showsFirstRows
    }

    /// The link is up and has a route: a try of the list on a link with no path (`.noPath`, a network
    /// switch under way) fails for the path, not for cmux, so it spends none of the rebind's tries.
    /// Codes of a channel open that failed on the way (the link, its relay, a timeout), not by the
    /// Mac's answer. Any other code is the Mac's host refusing (`unpaired`, `unavailable`, `refused`).
    static let transportFailureCodes: Set<String> = [
        "offline", "no-link", "closed", "eof", "timeout", "write_timeout", "reply_timeout", "transport", "signaling", "attach",
    ]

    /// The wait before an uncounted try (no route said, the Mac silent): the rebind's own steps, then
    /// every 30 s, and never under `noPathDrop`.
    static func uncountedRebindDelay(attempt: Int) -> Duration {
        max(noPathDrop, RetryBounds.workspacesRebindDelay(attempt: attempt) ?? .seconds(30))
    }

    static func hasRoute(_ phase: LinkMachine.Phase) -> Bool {
        if case .connected(_, .noPath, _) = phase { return false }
        return phase.isConnected
    }

    /// Says the Mac's list did not come, with Retry over the last-known rows. A list that reads live
    /// with no line under it (`listLive`) goes last-known first, so its view says so and Retry binds
    /// it. A bind's failure says "Offline" past the shared quiet bound (`holdOffline`); the list's
    /// deadline, already past that bound, says it `atOnce`.
    func failWorkspaces(_ session: MacSession, _ reason: String, atOnce: Bool = false) {
        let macID = session.macID
        noteListReading(session, false)
        store.setMacStarting(nil, macID: macID)
        session.daemonError = reason
        updateDiagnostics(session)
        if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
        if atOnce {
            store.handleMacData(.failed("Offline"), macID: macID)
        } else {
            holdOffline(macID)
        }
    }

    /// The one owner of "this Mac's list has no channel on its served link" (`WorkspaceSync.onChannelLost`:
    /// the Mac's daemon dropped the channel, or the setup of a new one got no answer). Everything else
    /// follows from what it writes to the store, so no screen keeps its own copy of the fact:
    /// - the list is last-known now (`.cached`): its rows are drawn stale, never claiming an agent works
    ///   or waits (`WorkspaceInbox`), and the Workspaces list says it is updating;
    /// - `retry(macID:)` binds it again, as it does any list that is not live (review H1: the store
    ///   stayed `.live`, so Retry only pinged a link that was fine, and Recovery said Connected);
    /// - the list binds again by itself, bounded (`rebindWorkspaces`), and after the last try says so.
    func workspacesChannelLost(_ session: MacSession, lostOn owner: any MacLink) {
        let macID = session.macID
        // A loss said after another bind already took its place is stale (`onChannelLost` comes after
        // the close is awaited). So is the loss of a channel another link opened: a standby's channel
        // that ends after a new link is served and before its bind binds (review L4 of #66704) would
        // cancel that bind's deadline and start a rebind beside it.
        guard sessions[macID] === session, let link = session.servedLink, session.currentLink === link,
              owner === link, session.workspaces.daemon == nil else { return }
        // The Mac's host refused the channel after it opened (a real link's refusal comes as a close with its
        // code): said as the refusal, its own loop retrying, never as a lost channel's silent tries (the rig on
        // 1506bc77: a warm launch with cmux on the Mac stopped logged six tries and "Updating…", never "Waiting
        // for cmux on this Mac…").
        if let refusal = session.workspaces.lostTo, workspacesRefused(session, link, refusal) { return }
        session.workspacesLost = true
        session.workspacesAwaitLinkDrop = false
        session.workspacesNoPathSince = nil
        // The bind's deadline no longer applies: each of the rebind's tries arms its own, and its last says so.
        session.workspacesTimeout?.cancel()
        session.workspacesTimeout = nil
        if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
        store.handleMacData(.connecting, macID: macID)
        // A list a rebind brought back that held a while: the next loss gets the tries over.
        if let held = session.workspacesRebindHeldSince, held.duration(to: instants.now()) >= RetryBounds.workspacesRebindHeld {
            resetWorkspacesRebindTries(session)
        }
        rebindWorkspaces(session, link)
    }

    /// A lost list whose rebind stopped because its link went down (`workspacesLost` still set, nothing
    /// said) binds again, its tries over, once that link is connected again. A missed probe's standby
    /// comes back as the same link, so no `linkChanged` binds it (review M2 at 2c70176b: the list stayed
    /// unbound, and not editable, on a link that was fine until the person tapped Retry). Asked on each
    /// phase change. A list whose last try said cmux isn't answering binds again once the link has
    /// dropped and come back (`workspacesAwaitLinkDrop`), or on Retry or a new link.
    func workspacesLinkBack(_ session: MacSession) {
        let macID = session.macID
        // A drop: the link not connected, or connected with no route (a network switch, Wi-Fi to
        // cellular, which a roam rides out on the same link) for at least `noPathDrop`. Its return is a
        // new path worth a try. A path monitor that flickers to no route and back is not a drop: each
        // flicker would start the six tries over, with no backoff kept between them.
        if session.workspacesAwaitLinkDrop, case .connected(_, .noPath, _) = session.link.phase {
            if session.workspacesNoPathSince == nil { session.workspacesNoPathSince = instants.now() }
            return
        }
        if let since = session.workspacesNoPathSince {
            session.workspacesNoPathSince = nil
            if since.duration(to: instants.now()) >= Self.noPathDrop { session.workspacesAwaitLinkDrop = false }
        }
        if !session.link.phase.isConnected { session.workspacesAwaitLinkDrop = false }
        guard session.workspacesLost, !session.workspacesAwaitLinkDrop, session.workspacesRebind == nil, session.link.phase.isConnected,
              sessions[macID] === session, let link = session.servedLink, session.currentLink === link,
              session.workspaces.daemon == nil, !listWhole(session) else { return }
        log.info("workspaces: their link is back: binding them again")
        resetWorkspacesRebindTries(session)
        store.handleMacData(.connecting, macID: macID)
        rebindWorkspaces(session, link)
    }

    private func resetWorkspacesRebindTries(_ session: MacSession) {
        session.workspacesRebindTries = 0
        session.workspacesUncountedTries = 0
        session.workspacesRebindHeldSince = nil
    }

    /// Binds the workspaces again on `link` after their channel was lost under it: soon, then 1 s,
    /// 2 s, 4 s, 8 s, 15 s apart (`RetryBounds.workspacesRebindDelay`), while `link` stays this
    /// Mac's served link and nothing else bound them. Before, nothing did while the link stayed up:
    /// the list stopped updating and every folder tap failed on the closed channel ("Couldn't
    /// expand …", 2026-11-28). A try that fails says nothing; after the last, the Mac's view says
    /// cmux on it is not answering, with Retry, over the last-known rows.
    ///
    /// A try runs only on a connected link, and ends once its channel delivers no reply bytes for the
    /// list's own bound (`workspacesDeadline`, `armWorkspacesDeadline`): a try still receiving a long
    /// list runs on. On a link that stays up and a Mac that answers nothing, the last says so within
    /// 30.25 s of waits and 10 s per try. A link that goes down ends the rebind without a word (the
    /// link's own state speaks for the Mac), and its return starts it over (`workspacesLinkBack`).
    /// Tries that ran out wait for the link to drop and come back (`workspacesAwaitLinkDrop`).
    private func rebindWorkspaces(_ session: MacSession, _ link: any MacLink) {
        // Single flight: a loss while the loop runs (one of its own tries failing in its setup) is
        // its own. A running loop is always this link's: a new link ends the old one (`linkChanged`).
        guard session.workspacesRebind == nil else { return }
        let macID = session.macID
        let id = UUID()
        // task-owner: stored in `session.workspacesRebind`; ended by a bind that holds, the tries running
        // out, a bind of the coordinator's own (`bindWorkspaces`), a new link (`linkChanged`) or
        // the Mac's removal (`closeSession`), through `endWorkspacesRebind`
        let task = Task { [weak self, weak session, clock] in
            /// Clears the slot only while it is still this loop's.
            @MainActor func finished() { if session?.workspacesRebind?.id == id { session?.workspacesRebind = nil } }
            /// Whether this loop still has the list to bind: its Mac is kept, `link` is still the served
            /// link, and the list did not come back.
            @MainActor func owns(_ coordinator: LiveCoordinator, _ owner: MacSession) -> Bool {
                coordinator.sessions[macID] === owner && owner.currentLink === link && owner.servedLink === link
                    && !coordinator.listWhole(owner)
            }
            var lastTimedOut = false
            while let tries = session?.workspacesRebindTries, let delay = RetryBounds.workspacesRebindDelay(attempt: tries) {
                do { try await clock.sleep(for: delay) } catch { return finished() }
                guard !Task.isCancelled, let coordinator = self, let owner = session, owns(coordinator, owner) else {
                    return finished()
                }
                // Tries run on a connected link only (review M2 at 2c70176b: while a missed probe held
                // the link as standby, all six went by in 30 s with nothing opened, then said cmux wasn't
                // answering, though nothing had asked it). The link's return binds the list again.
                guard owner.link.phase.isConnected else { return finished() }
                // No route said (a network switch under way, or a standby promoted with no path noted,
                // which can stay `.noPath` while its probes answer): the loop waits `noPathDrop` for a
                // route, then tries anyway, uncounted. A link that works binds the list; one with no
                // route spends none of the tries, so a long gap never ends in Offline (review B2 at
                // 6832b5ac, and its re-review at 7c5d21eb: a loop that ended on `.noPath` left a working
                // link's list dimmed).
                var counted = true
                if !Self.hasRoute(owner.link.phase) {
                    // Their own backoff, up to every 30 s, so a gap that lasts never spins.
                    let wait = Self.uncountedRebindDelay(attempt: owner.workspacesUncountedTries)
                    do { try await clock.sleep(for: wait) } catch { return finished() }
                    guard !Task.isCancelled, let coordinator = self, let owner = session, owns(coordinator, owner),
                          owner.link.phase.isConnected else { return finished() }
                    counted = Self.hasRoute(owner.link.phase)
                    // In the background an uncounted try waits for the foreground.
                    if !counted, coordinator.isBackgrounded { continue }
                }
                if counted { owner.workspacesRebindTries = tries + 1 }
                owner.workspacesTryHeard = false
                let serialBefore = owner.workspaces.connectionSerial
                log.info("workspaces: binding again after their channel was lost (try \(tries + 1, privacy: .public)\(counted ? "" : ", no route said: uncounted", privacy: .public))")
                // The try runs beside this loop, so the list's deadline can end it (`armWorkspacesDeadline`):
                // a setup the Mac never answers is closed at 10 s and counts as failed (review M1: each try
                // waited out the setup's 210 s pairing grace, with no Retry, while folder taps went into it).
                let attempt = Task { [weak coordinator, weak owner] in
                    guard let coordinator, let owner else { return }
                    let load = Task { await coordinator.loadWorkspaces(owner, link, prepared: nil) }
                    // Ended (the deadline, or this loop's end): the load stops; a channel it still opens is closed.
                    do { try await CancellableWait.until(load) } catch { load.cancel() }
                }
                if owner.workspacesRebind?.id == id { owner.workspacesRebind?.attempt = attempt }
                coordinator.armWorkspacesDeadline(owner, link)
                let pagesBefore = owner.workspaces.listResume?.count ?? 0
                await withTaskCancellationHandler { await attempt.value } onCancel: { attempt.cancel() }
                if !counted {
                    // Any answer from the Mac proves a route: a refusal, an error reply, any reply bytes.
                    // That try counts toward Offline; a silent one or a transport failure backs off.
                    var heard = owner.workspacesTryHeard
                    if !heard, owner.workspaces.connectionSerial != serialBefore, let line = owner.workspaces.lastLine {
                        heard = await line.replyBytes > 0
                    }
                    if heard { owner.workspacesRebindTries = tries + 1 } else { owner.workspacesUncountedTries += 1 }
                }
                // A try that read more of a long list before it stopped is progress, not a failure:
                // the tries start over, so a slow relay that keeps cutting a 110-page read finishes it.
                if (owner.workspaces.listResume?.count ?? 0) > pagesBefore { owner.workspacesRebindTries = 0 }
                // Ended (a new link, Retry, the Mac's removal): the deadline now is whoever ended it's.
                guard !Task.isCancelled else { return finished() }
                owner.workspacesTimeout?.cancel()
                owner.workspacesTimeout = nil
                // Back: it is held from the step that marked it live (`onTree`), not from here.
                if coordinator.listWhole(owner) {
                    owner.workspacesLost = false
                    owner.workspacesUncountedTries = 0
                    return finished()
                }
                // A try the link went down under failed for the link, not for cmux: nothing is said, and
                // the link's return starts the tries over.
                guard owner.link.phase.isConnected else { return finished() }
                lastTimedOut = attempt.isCancelled
            }
            finished()
            guard let coordinator = self, let owner = session, owns(coordinator, owner) else { return }
            log.error("workspaces: didn't bind after \(owner.workspacesRebindTries, privacy: .public) tries: waiting for Retry or the link's return")
            // Still lost: the link's return (after a drop) binds it again (`workspacesLinkBack`).
            owner.workspacesAwaitLinkDrop = true
            coordinator.noteListReading(owner, false)
            // A route that went while the last try ran is a drop from now: its return binds again.
            if case .connected(_, .noPath, _) = owner.link.phase, owner.workspacesNoPathSince == nil {
                owner.workspacesNoPathSince = coordinator.instants.now()
            }
            owner.daemonError = lastTimedOut ? Self.workspacesLate : (owner.workspaces.lastError ?? "the Mac closed the workspaces channel")
            coordinator.updateDiagnostics(owner)
            // The link reaches the Mac; cmux on it does not answer: its view offers Retry. Said after the
            // bounded tries (about 30 s), past the shared quiet bound.
            coordinator.store.handleMacData(.failed("Offline"), macID: macID)
        }
        session.workspacesRebind = MacSession.WorkspacesRebind(id: id, link: link, task: task)
    }

    /// Ends `session`'s rebind, if one runs: its slot clears now, so a later loss starts a new one.
    func endWorkspacesRebind(_ session: MacSession) {
        session.workspacesRebind?.task.cancel()
        session.workspacesRebind = nil
    }

    /// Says `macID`'s workspace list is offline only once the drop has lasted the shared quiet bound
    /// (``QuietStatusGate/threshold``; hq docs/handbook/connection-state-with-no-action-or-bound.md):
    /// a blip leaves the cached rows as they were, and a Mac back in time is never called offline.
    func holdOffline(_ macID: String) {
        guard offlineHolds[macID] == nil else { return }
        offlineHolds[macID] = Task { [weak self, clock] in
            do { try await clock.sleep(for: QuietStatusGate.threshold) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.offlineHolds[macID] = nil
            guard self.store.macData[macID]?.source != .live else { return }
            self.store.handleMacData(.failed("Offline"), macID: macID)
        }
    }

    /// The Mac answered: its offline hold ends unsaid.
    func endOfflineHold(_ macID: String) {
        offlineHolds.removeValue(forKey: macID)?.cancel()
    }

    /// The Mac's host says cmux on it is still starting (`mac-starting`): the list says so, and its deadline
    /// becomes the host's own stall bound from this word on. The host says each step (the Mac's restore
    /// reports every 5 s) and refuses the channel after 120 s with no word; this waits that and a margin, so a
    /// Mac that restores a large session for minutes is waited for, and one that went silent still fails.
    func macStarting(_ session: MacSession, _ starting: MacStarting) {
        guard sessions[session.macID] === session, let link = session.currentLink, !listLive(session) else { return }
        if store.macStarting[session.macID] == nil {
            log.info("workspaces: cmux on the Mac is still starting (\(starting.step.rawValue, privacy: .public)): waiting for it")
        }
        store.setMacStarting(starting, macID: session.macID)
        armWorkspacesDeadline(session, link, after: Self.macStartingDeadline)
    }

    /// Fails the workspace list when `link` brings nothing of it for a whole `after` (the list's own
    /// bound, or ``macStartingDeadline`` while the Mac says it is starting).
    ///
    /// The bound is on silence, not on the whole read (2026-12-07): each window in which the list's
    /// channel delivered reply bytes starts it again (events, such as tree deltas, do not). A list
    /// of 1,280 workspaces is about 5.6 MB, some 88 pages read one after another; over cellular or a relay that takes far longer than 10 s while
    /// pages keep arriving. The fixed bound failed it at 10 s every time ("workspaces did not arrive
    /// in time" exactly 10 s after the link was served), marked the cached rows failed, and each
    /// rebind's try was cut the same way, so the rows stayed dimmed while the Mac showed online.
    /// A channel that sends nothing for the bound still fails as before; each request of the read has
    /// its own bound from its last bytes too (`DaemonClient.requestReceiving`).
    private func armWorkspacesDeadline(_ session: MacSession, _ link: any MacLink, after: Duration = LiveCoordinator.workspacesDeadline) {
        session.workspacesTimeout?.cancel()
        // A re-arm while the Mac says it starts (the pairing gate's, a rebind's try) keeps the longer bound.
        let after = store.macStarting[session.macID] != nil ? max(after, Self.macStartingDeadline) : after
        session.workspacesTimeout = Task { [weak self, weak session, clock] in
            var heard = await Self.workspacesProgress(session)
            // Windows in a row with nothing of the list on a link that still answered.
            var quiet = 0
            while true {
                do { try await clock.sleep(for: after) } catch { return }
                guard let self, let session, session.currentLink === link, !self.listLive(session) else { return }
                let now = await Self.workspacesProgress(session)
                if now.isProgress(since: heard) {
                    heard = now
                    quiet = 0
                    continue
                }
                // Nothing of the list for a window. A link that still carries frames from the Mac has
                // the list's answer queued behind them (a chat's stream on a narrow relay: the setup's
                // first answer took 10 to 29 s there, link_list_bench), or is changing paths: ending the
                // try opens a new channel behind the same queue, every window, and the list never
                // arrived (cellular, 2026-12-09). Such a link gets `workspacesQuietWindows` in all;
                // a silent one fails at the first, as before.
                quiet += 1
                guard quiet < Self.workspacesQuietWindows, await WorkspaceSync.answers(link, within: after) else { break }
                log.notice("workspaces: nothing of the list for \(quiet, privacy: .public) window(s) on a link that still answers: waiting")
            }
            guard let self, let session, session.currentLink === link, !self.listLive(session) else { return }
            // The Mac holds the daemon channel while its person answers "Allow … to connect?"
            // on this link; pairing re-arms the deadline once it passes, and a refusal or
            // timeout fails the channel itself.
            if session.pairingState.isWaiting { return }
            // A Mac that said it starts and then went quiet past its bound: the next try starts unsaid.
            self.store.setMacStarting(nil, macID: session.macID)
            // A rebind owns the list now: its try under way ends here and counts as failed, and its
            // last try says so (review M1, L4).
            if let rebind = session.workspacesRebind {
                log.error("workspaces: a try to bind them again got no answer in time")
                rebind.attempt?.cancel()
                return
            }
            if await self.resumeWorkspaces(session, link) { return }
            // Part of the list is on screen and its read's channel is already gone: the list did
            // arrive in part, and the rest is the rebind's to read (its own tries and bounds say a
            // failure), never "did not arrive" over those rows (the rig on bfdc3688: logged 12 s
            // after the first rows, mid-resume).
            if session.showsFirstRows, session.workspaces.daemon == nil {
                if session.workspacesRebind != nil { return }
                if let served = session.servedLink, served === link {
                    log.info("workspaces: part of the list shown and its channel gone: reading the rest on a new one")
                    self.workspacesChannelLost(session, lostOn: link)
                    return
                }
                // Not served (a pairing again, #77084's re-pair): nothing will read the rest, so the
                // part says so, with Retry, instead of standing as the list.
            }
            log.error("workspaces did not arrive in time")
            self.failWorkspaces(session, Self.workspacesLate, atOnce: true)
        }
    }

    /// The list's bound on `link` (tests: a state the coordinator reaches only through a race).
    func armWorkspacesDeadlineForTests(_ session: MacSession, _ link: any MacLink) {
        armWorkspacesDeadline(session, link)
    }

    /// A paged read of the list that got part of the way and then stopped (a page that stalled on a
    /// slow relay, its channel silent past the bound) on a link that is still connected: its channel
    /// closes, which is a loss of the list's channel (`workspacesChannelLost`), and the rebind's next
    /// try goes on from the page where the read stopped (`WorkspaceSync.listResume`), never from the
    /// first. Before, the read was failed for good at that point ("Updating…" for about two minutes
    /// over TURN, then dimmed rows that never came back; the real-link rig, 2026-12-08). False when
    /// nothing was read yet (a Mac that answers nothing still fails as before).
    ///
    /// A list showing its first rows (`showsFirstRows`, a cold load) that stopped goes the same way
    /// even with no page kept to go on from: failing it left its channel open and nothing to read the
    /// rest, and a later read on that channel showed its part as the live list (the rig, 2026-12-08:
    /// a 15 s drop the link never reported, then partial rows, undimmed, with no Retry, for good).
    func resumeWorkspaces(_ session: MacSession, _ link: any MacLink) async -> Bool {
        guard session.currentLink === link, session.link.phase.isConnected,
              let client = session.workspaces.daemon else { return false }
        let resume = session.workspaces.freshResume.flatMap { $0.macID == session.macID ? $0 : nil }
        guard resume != nil || session.showsFirstRows else { return false }
        log.info("workspaces: the list stopped after \(resume?.count ?? 1, privacy: .public) pages: going on on a new channel")
        noteListReading(session, true)
        await client.close()
        return true
    }

    /// What the list's channel has delivered so far: which channel, and how many bytes of replies on
    /// it (``DaemonClient/replyBytes``; tree events a busy Mac keeps sending are not progress).
    struct WorkspacesProgress: Equatable {
        /// The line's serial (`WorkspaceSync.connectionSerial`), never reused as an object's address can be.
        var channel: Int?
        var bytes: UInt64

        /// Bytes came since `before` (on the same channel, or any on a channel opened since): an
        /// open that the Mac never answers is not progress.
        func isProgress(since before: WorkspacesProgress) -> Bool {
            channel == before.channel ? bytes > before.bytes : bytes > 0
        }
    }

    static func workspacesProgress(_ session: MacSession?) async -> WorkspacesProgress {
        guard let client = session?.workspaces.daemon else { return WorkspacesProgress(channel: nil, bytes: 0) }
        let serial = session?.workspaces.connectionSerial
        // The list's pages come on a channel of their own (`WorkspaceListLane`): its bytes are the list's too.
        let lane: UInt64 = await session?.workspaces.listLaneBytes ?? 0
        return WorkspacesProgress(channel: serial, bytes: await client.replyBytes + lane)
    }

    /// Retry the Mac represented by the global connection banner.
    public func retryConnection() {
        // Phase observation can lag a Retry tap. Prefer the banner's owner,
        // but keep the focused link retryable before its banner is published.
        let macID = banner?.identity ?? focusedMacID
        guard !store.isOffline, let macID else { retry(); return }
        // Missing or offline targets need registration and refreshed discovery,
        // not just a touch of the link against stale presence.
        guard let session = sessions[macID], session.link.target != nil,
              session.link.phase != .macOffline else { retry(); return }
        retry(macID: macID)
    }

    /// Retry for a Mac (the Workspaces Retry and Reconnect): pairs the link
    /// again when the Mac refused it or nobody answered, reloads the
    /// workspaces on a live link, redials a waiting one, or opens its link.
    public func retry(macID: String) {
        guard let session = sessions[macID], session.link.target != nil else {
            // Its link opens; the focus (banner, Chief) stays where it is.
            touch(macID)
            return
        }
        if session.link.phase.isConnected, let current = session.currentLink, session.servedLink === current,
           store.workspacesRefusalNow(macID) == .needsPairing {
            // The Mac is asking its person now: that answer pairs this iPhone, a second ask would only cut it off.
            if session.pairingState.isWaiting { return }
            // The Mac's host no longer knows this iPhone (`unpaired` on its workspace list): opening the same
            // channel again is refused again, so pair again on this link, as after a pairing that failed.
            session.servedLink = nil
            session.acpmux.macLink = nil
            session.pairingGate = nil
            session.pairingRetry?.cancel()
            session.pairingRetry = nil
            setPairing(.idle, for: session)
            store.handleMacData(.connecting, macID: macID)
            Task { [weak self] in await self?.serve(session, current) }
            return
        }
        if session.link.phase.isConnected, let current = session.currentLink, session.servedLink == nil,
           let gate = session.pairingGate, gate.link === current {
            // Review M2: the link is up but its pairing failed. Ask again on it, so an
            // Allow given on the Mac since (or a prompt answered now) takes effect.
            session.pairingGate = nil
            setPairing(.idle, for: session)
            store.handleMacData(.connecting, macID: macID)
            Task { [weak self] in await self?.serve(session, current) }
            return
        }
        if session.link.phase.isConnected, let servedLink = session.servedLink, !listLive(session) {
            store.handleMacData(.connecting, macID: macID)
            bindWorkspaces(session, servedLink)
        } else if case .connecting = session.link.phase, session.link.lastFailure != nil {
            // A retry dial is in flight after a failure (Connect your Mac's "Can't reach" row):
            // `.foreground` does nothing mid-dial, and the dial may wait out its 25 s timeout. The
            // person asked now: start over (`.target(nil)` then the target again).
            if let target = session.link.target {
                session.link.send(.target(nil))
                session.link.send(.target(target))
            }
        } else {
            session.link.send(.foreground)
        }
    }

    /// Asks the Mac's host which link protocol it speaks. A host that refuses
    /// the `version` service is from before link protocol 2 (control frames
    /// ahead of data, no reader stalls) and drops links under load.
    private func checkVersion(_ session: MacSession, _ link: any MacLink) async {
        let macID = session.macID
        guard let channel = try? await LinkDeadline.run(
            timeout: .seconds(15),
            operation: { try await link.openChannel(service: "version", args: [:]) },
            onDiscard: { await $0.close(code: "eof", reason: "version expired") }
        ) else { return }
        defer { Task { await channel.close(code: "eof", reason: "") } }
        let reply: Data?
        do {
            reply = try await LinkDeadline.run(
                // This channel was opened behind auth, before its Allow prompt.
                timeout: LinkPairing.authorizationTimeout + DaemonClient.defaultDeadline,
                operation: { try await channel.receive() },
                onCancel: { await channel.close(code: "eof", reason: "version expired") }
            )
        } catch { return }
        // Only a host without the service is old; another refusal (`unpaired` while pairing
        // fails) says nothing about its protocol.
        if reply == nil, let closed = channel.closedBy, closed.code != "unknown_service" { return }
        let object = reply.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let protocolVersion = object?["link"] as? Int ?? 1
        let capabilities = Set(object?["capabilities"] as? [String] ?? [])
        if store.macCapabilities[macID] != capabilities { store.macCapabilities[macID] = capabilities }
        // The Mac is up and said what it serves: Chief info's Computer card reads its Cloud directory again.
        ChiefComputer.shared.macChanged()
        log.info("Mac host: \(object?["hostd"] as? String ?? "before 0.2", privacy: .public), link protocol \(protocolVersion, privacy: .public)")
        let outdated = protocolVersion < 2
        guard outdated != session.outdated else { return }
        session.outdated = outdated
        phaseChanged(session)
    }

    /// Opens `auth` on `link` (no round trip); nil without pairing keys.
    private func openPairing(_ link: any MacLink, macID: String) async -> Result<LinkPairing.Opened, LinkError>? {
        guard let pairing else { return nil }
        return await pairing.open(link: link, macID: macID)
    }

    /// The pairing state of a Mac's link; the focused Mac's is the shell's.
    /// `access`: what Connect your Mac says when the state alone is too little (a refusal's
    /// sentence and whether asking again helps); nil derives it from `state`.
    private func setPairing(_ state: LinkPairing.State, for session: MacSession, access: MacAccess? = nil) {
        session.pairingState = state
        if session === focused { publishPairing() }
        let access = access ?? MacAccess(state)
        if macAccess[session.macID] != access { macAccess[session.macID] = access }
    }

    /// Whether the shell may tell the person about `session`'s pairing (its "Approve this iPhone on
    /// …" banner, a refusal): only for the Mac they are using. That is the Mac they picked, the one
    /// screen they have open, or their only Mac. The focus also falls to the first online Mac when
    /// the picked one drops off for a moment (``LinkMachine/target(in:remembered:current:)``), and
    /// a Mac reached that way asks nobody unprompted (2026-12-03: "Approve this iPhone on
    /// Abdulaziz's MacBook Pro (2)" while Aziz worked on his other Mac). Its own screens (Connect
    /// your Mac, its workspaces) still say where it stands.
    func asksPerson(about session: MacSession) -> Bool {
        Self.asksPerson(about: session.macID, showing: showingMacs, team: store.activeTeam)
    }

    /// ``asksPerson(about:)`` for Mac `macID`, the screens' `showing` Macs (nil: every Mac) and the
    /// active team.
    nonisolated static func asksPerson(about macID: String, showing: Set<String>?, team: Team?) -> Bool {
        if let showing, showing == [macID] { return true }
        guard let team else { return false }
        if let picked = team.pickedMacID { return picked == macID }
        return team.macs.count == 1 && team.macs.first?.id == macID
    }

    /// The shell's pairing state: the focused Mac's, quiet (``LinkPairing/State/idle``) for a Mac
    /// the person is not using (``asksPerson(about:)``).
    func publishPairing() {
        var state = focused.pairingState
        switch state {
        case .idle, .held, .paired: break
        default: if !asksPerson(about: focused) { state = .idle }
        }
        if pairingState != state { pairingState = state }
    }

    /// The person opened `macIDs` (one Mac's screens): a Mac whose last ask lapsed with nobody
    /// answering, or that is not ready yet, is asked again now, on its current link, rather than on
    /// a timer. A Mac that refused this iPhone waits for the person (Retry).
    func askAgainOnOpen(_ macIDs: Set<String>?) {
        publishPairing()
        guard let macIDs, macIDs.count == 1, let macID = macIDs.first, let session = sessions[macID],
              session.pairingGate != nil, case .failed = session.pairingState else { return }
        log.info("pairing: the person opened a Mac whose ask lapsed; asking again")
        retry(macID: macID)
    }

    /// Proves this phone's keys on `auth`, starting at once off the main actor
    /// (the Mac holds the `daemon` answers until it passes). The task's value
    /// is false when the Mac refused it.
    private func startPairing(_ session: MacSession, _ link: any MacLink, auth: Result<LinkPairing.Opened, LinkError>?) -> Task<Bool, Never> {
        guard let pairing, let auth else { return Task { true } }
        let name = session.name.isEmpty ? "your Mac" : session.name
        let macID = session.macID
        let keys = pairing.keys
        let onWaiting: @MainActor @Sendable () -> Void = { [weak self, weak session] in
            // Only the current link's pairing speaks for the banner (review M1).
            guard let self, let session, session.currentLink === link else { return }
            self.setPairing(keys.takeReplaced() ? .waitingAfterNewKeys(mac: name) : .waiting(mac: name), for: session)
        }
        // Held while the Mac's app decides: the link waits, and nobody is asked to approve anything.
        let onHeld: @MainActor @Sendable () -> Void = { [weak self, weak session] in
            guard let self, let session, session.currentLink === link, !session.pairingState.asksPerson else { return }
            self.setPairing(.held(mac: name), for: session)
        }
        let outcome = Task.detached { await pairing.finish(auth, macID: macID, onHeld: onHeld, onWaiting: onWaiting) }
        return Task { @MainActor [weak self, weak session] in
            let outcome = await outcome.value
            guard let self, let session, session.currentLink === link else { return false }
            switch outcome {
            case .paired(let macDevice):
                self.setPairing(.paired, for: session)
                session.pairingRetries = 0
                session.acpmux.approver = AcpmuxHub.Approver(phoneID: pairing.phoneID, macDevice: macDevice) { _ in
                    try keys.approvalSigner()
                }
                return true
            case .legacy:
                self.setPairing(.idle, for: session)
                session.pairingRetries = 0
                return true
            case .refused(let error):
                log.error("pairing refused: \(error.code, privacy: .public) \(error.message, privacy: .public)")
                if error.code == "denied" {
                    self.setPairing(.denied(mac: name), for: session)
                } else {
                    // Connect your Mac says the failure as a sentence, with Try Again only when it can help.
                    self.setPairing(.failed(LinkPairing.refusalText(error)), for: session, access: .failure(error))
                }
                self.schedulePairingRetry(session, link, after: error.code)
                return false
            }
        }
    }

    /// Asks the Mac again on `link` by itself after a refusal, so a Mac that becomes ready (or
    /// a prompt answered late) lets the phone in without the person tapping Retry or relaunching
    /// the Mac app. Runs while `link` stays this Mac's current, unserved link.
    func schedulePairingRetry(_ session: MacSession, _ link: any MacLink, after code: String) {
        session.pairingRetry?.cancel()
        guard let delay = LinkPairing.retryDelay(after: code, attempt: session.pairingRetries) else { return }
        session.pairingRetries += 1
        let macID = session.macID
        // task-owner: stored in `session.pairingRetry`; a newer refusal or retry cancels it
        session.pairingRetry = Task { [weak self, weak session, clock] in
            do { try await clock.sleep(for: delay) } catch { return }
            guard let self, let session, self.sessions[macID] === session, session.currentLink === link,
                  session.servedLink == nil else { return }
            log.info("pairing: asking the Mac again (attempt \(session.pairingRetries, privacy: .public))")
            self.retry(macID: macID)
        }
    }

    /// Settings → Devices → "Remove This iPhone from My Macs": asks every
    /// linked Mac to forget this phone, deletes this account's pairing keys
    /// (so no Mac that approved them can be reached with them again), and
    /// redials, so the next links ask the Macs to allow this iPhone again.
    /// Sign-out does not do this: it keeps the phone's identity and approvals
    /// (verify/persistence.md). One removal at a time (review m4: a second
    /// one racing it would load, and so create, new keys mid-unpair).
    public func removeThisPhoneFromMacs() async {
        guard let pairing, !removalRunning else { return }
        removalRunning = true
        defer { removalRunning = false }
        for session in sessions.values {
            guard let link = session.currentLink else { continue }
            await pairing.unpair(link: link, macID: session.macID)
        }
        // Drop the links the Macs approved with the old keys before they go, so
        // nothing on them loads (and so makes) new keys mid-removal; then dial again.
        let hadLinks = sessions.values.contains { $0.link.target != nil }
        for session in sessions.values { session.link.send(.target(nil)) }
        // No Mac knows this iPhone now: the sign-ins they handed over and the choices go too.
        await MacSignIns.shared.forgetAll()
        // The Macs forgot this iPhone's folder grants with its pairing (hostd drop_phone): the choices go too.
        MacFolderAccess.shared.forgetAll()
        pairing.keys.reset()
        pairing.push?.reset(user: userID)
        removedFromMacsCount += 1
        if hadLinks { retarget() }
    }

    /// Account deletion, after the service forgot the account: this phone's
    /// keys and device ids for it go too (they can never be used again).
    public func forgetThisPhone() {
        accountDeleted = true
        pairing?.keys.reset()
        pairing?.push?.reset(user: userID)
        pairing?.pins.removeAll()
        DeviceIdentity.forget(userID: userID, store: secrets)
    }

    // MARK: Terminals, files, uploads

    /// A live session for a terminal tab of a Mac (`s<surface>`), or nil
    /// when the tab is not a daemon surface. `macID` names the tab's Mac (tab
    /// ids repeat across Macs); the session opens its channels on that Mac's
    /// link only. Without a link it says so and attaches when the link comes
    /// back (as after any drop).
    ///
    /// Before the Mac's list came in this run (`owner.tree` nil: a cold launch that restores the
    /// tab), a tab the phone kept (`KeptTerminals`) gets its session from that: it attaches as
    /// soon as the link serves, beside the list's read, once the Mac confirms the kept terminal
    /// is still on the tab's surface (`DaemonTerminalSession.fromKept`). Before, the session
    /// waited for the tree, which comes with the list's last page.
    ///
    /// `preview`: a session that only draws the tab's card frame (`TerminalPreviewCapture`). It
    /// never claims a size, and the tab is not kept as opened or its Mac dialled for it.
    public func terminalSession(tabID: String, programName: String, macID: String? = nil, preview: Bool = false) -> DaemonTerminalSession? {
        guard let owner = session(tabID: tabID, macID: macID), let place = terminalPlace(tabID: tabID, owner: owner) else { return nil }
        let surface = place.surface
        // The daemon titles a shell tab with its folder; the composer says "Send to <program>".
        let program = programName.hasPrefix("/") || programName.hasPrefix("~") || programName.isEmpty ? "terminal" : programName
        let info = ["name": deviceName, "kind": "ios", "device_kind": DeviceInstanceName.deviceKind, "device_name": deviceName, "device_id": identity.link]
        let terminalID = place.terminalID
        let account = userID
        // A tab opened from the list is kept for the next launch, which attaches it before the list.
        if !preview { keptTerminals.opened(place, tabID: tabID, account: account, macID: owner.macID, tree: owner.tree) }
        // Each open reads the Mac's session now, not the one this tab was made on: a
        // session closed and made again (a team reload) serves the same tab.
        let macID = owner.macID
        let open: @Sendable () async throws -> DaemonClient = { [weak self] in
            guard let link = await self?.session(macID: macID)?.servedLink else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            // The terminal's output as one deflate stream, from a Mac that sends it (`DeflateStream`).
            let asks = DevSwitch.terminalDeflateStream.current() != "off"
            let args = DeflateStream.args(macCapabilities: asks ? await self?.store.macCapabilities[macID] : nil)
            let channel = try await TerminalOutputLane.open(on: link, args: args)
            return DaemonClient(channel: channel, eventCapacity: BoundedDaemonEventBuffer.defaultCapacity)
        }
        let terminal = DaemonTerminalSession(surface: surface, terminalID: terminalID, tabResourceID: place.tabResourceID,
                                             programName: program, clientInfo: info, open: open, openInput: { [weak self] in
            // Keystrokes ride the link's input lane (PROTOCOL.md "Lanes"), another stream that
            // can overtake `auth`: it opens only once pairing passed (review m6).
            guard let self, let owner = await self.session(macID: macID) else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            let link = try await self.pairedLink(owner)
            let channel = try await link.openInputChannel(service: "daemon", args: [:])
            return DaemonClient(channel: channel, eventCapacity: BoundedDaemonEventBuffer.defaultCapacity)
        }, fromKept: place.kept, generation: place.generation)
        if preview {
            terminal.makePreviewOnly()
            terminal.macName = owner.name
            return terminal
        }
        if place.kept {
            // The Mac did not confirm it: the next launch does not try it again.
            terminal.onKeptStale = { [weak self] in self?.keptTerminals.forget(account: account, macID: macID, tabID: tabID) }
            ConnectTimeline.shared.mark("terminal_from_kept", detail: tabID)
        }
        terminal.macName = owner.name
        // Its channel died or went silent: the link is checked at once too.
        terminal.onLinkSuspect = { [weak self] in self?.sessions[macID]?.link.suspect() }
        // A ping its channel did not answer: a ping on a second channel opened the same way says
        // whether the channel is stuck or the link is silent or full (TerminalLinkCheck).
        terminal.linkCheck = .secondChannel(open: open)
        owner.terminals.removeAll { $0.session == nil }
        owner.terminals.append(MacSession.WeakTerminal(session: terminal, tabID: tabID))
        // The tab dials its Mac now (a closed link opens, a cached "offline" is tried),
        // and says offline only once that link's state does: never before a dial.
        openSurface(macID: macID)
        terminal.setMacOffline(sessions[macID]?.terminalsOffline ?? false)
        return terminal
    }

    /// The Mac's whole list came: every session made from what the phone kept (`KeptTerminals`)
    /// hears what the list says of its tab.
    func terminalsListed(_ tree: DaemonTree, session: MacSession) {
        keptTerminals.listed(tree, account: userID, macID: session.macID,
                             sessions: session.terminals.compactMap { made -> (tabID: String, session: DaemonTerminalSession)? in
                                 guard let terminal = made.session, let tabID = made.tabID else { return nil }
                                 return (tabID, terminal)
                             })
    }

    /// Where a terminal tab of `owner` is (`KeptTerminals.place`): from the Mac's list, or, before
    /// the list came in this run, from what the phone kept of the tab.
    private func terminalPlace(tabID: String, owner: MacSession) -> KeptTerminals.Place? {
        keptTerminals.place(tabID: tabID, account: userID, macID: owner.macID, tree: owner.tree)
    }

    /// Whether the phone holds (or is opening) a link to the Mac.
    public func isLinked(macID: String) -> Bool {
        sessions[macID]?.link.target != nil
    }

    /// The Macs with a link now.
    public var linkedMacIDs: [String] {
        sessions.values.filter { $0.link.target != nil }.map(\.macID)
    }

    /// Pull to refresh on the Workspaces list: every linked Mac lists again, all at once. Each Mac's
    /// rows show as its list answers (`WorkspaceSync.onTree`), so a slow or asleep Mac never holds
    /// another's back. A Mac whose list is already out joins it (`refresh(joining:)`). The pull waits
    /// for each Mac at most ``workspacesPullWait``; a list still out then carries on and shows when it
    /// answers. Before, the Macs listed one after another, each waiting for the last: a Mac that never
    /// answered held the others' rows and the pull for its whole list deadline (2026-12-05).
    public func refreshWorkspaces() async {
        let syncs = sessions.values.map(\.workspaces).filter { $0.daemon != nil }
        let wait = workspacesPullWait
        let clock = clock
        await withTaskGroup(of: Void.self) { group in
            for sync in syncs {
                // `race` stops waiting at `wait` without a group of its own; the list goes on.
                group.addTask { _ = await LinkController.race(timeout: wait, clock: clock) { await sync.refresh(joining: true) } }
            }
        }
    }

    /// Opens the Mac's link if it was idle and waits for its agents (acpmux) to answer, up to
    /// `timeout`: New Agent Chat from Shortcuts may run before anything linked that Mac.
    public func agentsReady(on macID: String, timeout: Duration = .seconds(20)) async -> Bool {
        guard canLink(macID: macID) else { return false }
        touch(macID)
        guard let session = sessions[macID] else { return false }
        return await session.acpmux.waitUntilReady(timeout: timeout, clock: clock)
    }

    /// The Mac was used now: its link opens if it was closed, and stays while recent.
    public func touch(_ macID: String) {
        lastShown[macID] = instants.now()
        applyLinks()
    }

    /// A surface of the Mac opened on screen (a terminal or browser tab): its link
    /// opens as for `touch`, and dials now even when presence, a cached list or an
    /// earlier failure says the Mac is offline. Offline is shown only after this
    /// dial fails (Leo, 2026-11-21: "we need to be able to do that ... just
    /// connect the s*** from iOS to Mac").
    public func openSurface(macID: String) {
        touch(macID)
        sessions[macID]?.link.send(.open)
    }

    /// Whether the Mac's tree lists the tab (it would get a live session now).
    public func hasLiveSession(tabID: String, macID: String?) -> Bool {
        guard let owner = session(tabID: tabID, macID: macID) else { return false }
        return terminalPlace(tabID: tabID, owner: owner) != nil
    }

    /// The Mac's screen of a terminal tab as plain text (`read-screen`), for the grid card of a
    /// tab that has no frame of its page (D5). On the Mac's workspace list channel when it is
    /// up (a `daemon` channel that stays open: the callers send one read at a time,
    /// `TerminalCardScreenQueue`); before that list is up, on one short-lived channel as before
    /// (every read opened its own). Nil without a link or on any failure. Never for a tab the
    /// Mac parked: the read would start its shell (`WorkspaceTab.isParked`).
    public func terminalScreenText(tabID: String, macID: String? = nil) async -> String? {
        guard let owner = session(tabID: tabID, macID: macID), let surface = owner.tree?.surfaces[tabID] else { return nil }
        if let shared = owner.workspaces.daemon {
            return Self.screenText(try? await shared.request("read-screen", params: ["surface": surface]))
        }
        guard let link = owner.servedLink,
              let channel = try? await link.openChannel(service: "daemon", args: [:]) else { return nil }
        let client = DaemonClient(channel: channel)
        await client.start()
        defer { Task { await client.close() } }
        return Self.screenText(try? await client.request("read-screen", params: ["surface": surface]))
    }

    /// The text of a `read-screen` reply; nil for a refusal or anything else.
    nonisolated static func screenText(_ reply: Data?) -> String? {
        guard let reply, let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              object["ok"] as? Bool != false,
              let data = object["data"] as? [String: Any] else { return nil }
        return data["text"] as? String
    }

    /// Files and Links previews for a terminal tab: real files on its Mac over
    /// the `file` service, relative paths resolved against the tab's directory.
    public func terminalArtifactSource(tabID: String, macID: String? = nil) -> any ArtifactSource {
        let owner = session(tabID: tabID, macID: macID)
        // Before the list: the folder the tab had when it was last listed.
        let kept = owner.flatMap { $0.tree == nil ? keptTerminals.entry(account: userID, macID: $0.macID, tabID: tabID)?.directory : nil }
        let directory = owner?.tree?.directories[tabID] ?? kept
        let scope = owner.flatMap {
            ArtifactThumbnailOwner.remote(accountID: userID, macID: $0.macID,
                                          resource: "terminal:\(tabID):\(directory ?? "")")
        }
        return LinkFileArtifactSource(macName: owner?.name ?? "your Mac", baseDirectory: directory,
                                      thumbnailCacheScope: scope) { [weak owner] in
            await owner?.servedLink
        }
    }

    /// Sends a terminal attachment to the tab's Mac (the `upload` service)
    /// into the tab's folder, next to acpmux's attachments, or the Mac's own
    /// uploads folder when the tab has none; returns the file's path there.
    public func terminalUploader(tabID: String, macID: String? = nil) -> AttachmentUploads.Uploader {
        { [weak self] payload, name, progress in
            guard let self else { throw LinkUpload.Failure(code: "offline", message: "the Mac isn't connected") }
            // Uploads start as an attachment is added (the composer's chip waits meanwhile): a
            // link that is coming back is waited for, as a resumed upload waits for it.
            if self.session(tabID: tabID, macID: macID)?.servedLink == nil {
                _ = await self.waitUntil(within: .seconds(120)) { [weak self] in
                    self?.session(tabID: tabID, macID: macID)?.servedLink != nil
                }
            }
            try Task.checkCancellation()
            guard let owner = self.session(tabID: tabID, macID: macID), let link = owner.servedLink else {
                throw LinkUpload.Failure(code: "offline", message: "the Mac isn't connected")
            }
            let cwd = LinkUpload.folder(owner.tree?.directories[tabID])
            // A file's upload goes on over the Mac's next link when this one drops mid-file.
            let resume = LinkUpload.Resume { [weak self] in
                guard let self else { return nil }
                let back = await self.waitUntil(within: .seconds(120)) { [weak self] in
                    self?.session(tabID: tabID, macID: macID)?.servedLink != nil
                }
                return back ? await self.session(tabID: tabID, macID: macID)?.servedLink : nil
            }
            do {
                return try await LinkUpload.upload(payload, name: name, cwd: cwd, over: link, resume: resume, progress: progress)
            } catch let failure as LinkUpload.Failure where cwd != nil && (failure.code == "forbidden" || failure.code == "not_found") {
                return try await LinkUpload.upload(payload, name: name, cwd: nil, over: link, resume: resume, progress: progress)
            }
        }
    }

    // MARK: Chief

    /// Chief runs on its own Mac's link (``chiefHome()``): the Mac the person picked, else the one
    /// Chief is on, else the focused one. Called when the focus or the pick may have changed: when
    /// Chief's Mac is another one now and its link is served, Chief moves to it. A focus that fell
    /// to another Mac because Chief's Mac dropped off moves nothing: Chief stays on its Mac, offline,
    /// with the conversation this phone keeps for it.
    func chiefFollowsFocus() {
        let home = chiefHome()
        guard chiefMacID != home else { return }
        guard let home else {
            // No Mac at all (none listed, none focused): Chief has none.
            chiefOffline()
            return
        }
        guard let owner = sessions[home], let link = owner.servedLink else {
            // Chief on a Mac whose link is not up: offline on it. Name the Mac: the conversation
            // this phone keeps for it shows, and what is written meanwhile (the outbox, its cloud
            // copy) is for this Mac, not for whichever Mac connects next.
            let wasLive = chiefMacID != nil
            if wasLive { chiefOffline(cloudCopy: false) }
            let session = ChiefSession.shared
            let moved = session.macID != home
            if moved {
                // The name shows in "Waiting for <Mac>…": this Mac's, or none when the phone
                // knows no name for it.
                let name = sessions[home]?.name ?? listedMacName(home)
                session.macName = name?.isEmpty == false ? name : nil
                session.macID = home
            }
            if moved || wasLive { useChiefCloudCopy(macName: session.macName) }
            return
        }
        Task { [weak self] in
            // Its pairing passes first (a refused link serves nothing).
            if let gate = owner.pairingGate, gate.link === link, !(await gate.passed.value) { return }
            guard let self, self.chiefHome() == owner.macID, owner.servedLink === link else { return }
            await self.startChief(link, on: owner)
        }
    }

    /// `waitsForLink`: the link of Chief's Mac dropped and is coming back (sends wait in Chief's
    /// outbox); otherwise Chief has no Mac now (sign-out, another team) or moves to another.
    /// `cloudCopy`: false when the caller names another Mac next and asks for that Mac's copy.
    func chiefOffline(waitsForLink: Bool = false, cloudCopy: Bool = true) {
        chiefMacID = nil
        chiefLink = nil
        guard chiefLive else { return }
        // Live mode never falls back to the mock Chief.
        ChiefSession.shared.use(ChiefOfflineBackend(waitsForLink: waitsForLink))
        ChiefSession.shared.status = nil
        chiefLive = false
        if cloudCopy { useChiefCloudCopy(macName: ChiefSession.shared.macName) }
    }

    /// With no link to the Mac, Chief reads the Mac's cloud copy and its
    /// messages wait in the cloud for the Mac (a450, logs/iphone-chief-DESIGN.md);
    /// nothing changes when the Mac publishes no copy or a link came back meanwhile.
    func useChiefCloudCopy(macName: String?) {
        // task-owner: one host lookup; ends with the swap or nothing
        Task { [weak self] in
            guard let replica = await ChiefSources.shared.macReplica(named: macName) else { return }
            let session = ChiefSession.shared
            guard let self, self.chiefLink == nil, session.backend is ChiefOfflineBackend else {
                replica.close()
                return
            }
            session.use(replica)
            session.status = ChiefSources.macOfflineReason
        }
    }

    /// Chief on the Mac: its Chief owner over the link's scoped `chief`
    /// channel (cmux-mobile-host). Every failure leaves Chief offline with the
    /// reason; there is no stand-in Chief.
    private func startChief(_ link: any MacLink, on owner: MacSession) async {
        // One Chief per link: focus and serving can both ask for it.
        guard chiefLink != ObjectIdentifier(link as AnyObject) else { return }
        chiefLink = ObjectIdentifier(link as AnyObject)
        let session = ChiefSession.shared
        chiefMacID = owner.macID
        chiefStarting = true
        // Every way out ends a Try Again in flight, even one for a link replaced meanwhile.
        defer {
            chiefStarting = false
            session.endReconnect()
        }
        // Try Again on Chief's unavailable bar opens the channel again on this link.
        session.reconnect = { [weak self] in self?.retryChief() }
        session.macName = owner.name
        // A file a Chief message links to previews from this Mac (absolute paths only).
        let fileScope = ArtifactThumbnailOwner.remote(accountID: userID, macID: owner.macID, resource: "chief")
        session.fileSource = LinkFileArtifactSource(macName: owner.name, baseDirectory: nil,
                                                    thumbnailCacheScope: fileScope) { [weak owner] in
            await owner?.servedLink
        }
        // Chief's settings show this Mac's last known model until it answers.
        session.macID = owner.macID
        // A newer link (or Chief on another Mac) took over while this one was opening: leave it be.
        func current() -> Bool { chiefHomeID == owner.macID && (owner.currentLink as AnyObject?) === (link as AnyObject) }
        func offline(_ reason: String) {
            guard current() else { return }
            // Try Again may open it on this link again.
            chiefLink = nil
            chiefStatus = reason
            session.status = reason
            if chiefLive || !(session.backend is ChiefOfflineBackend) {
                session.use(ChiefOfflineBackend(reason: reason))
            }
            chiefLive = false
            MacHomeFeed.shared.forget(unless: owner.macID)
            log.info("chief unavailable: \(reason, privacy: .public)")
            useChiefCloudCopy(macName: owner.name)
        }
        do {
            // Chief's conversation and its photo bytes never share a channel (Aziz, 2026-12-11: "the
            // actual heavy media payloads should never be in the same channel as the main input"):
            // the conversation's lines (pages, events, sends) go over this one, and photo, video and
            // file bytes over a second, opened when first needed. Neither is on the link's input
            // lane, which is the keys': a 56 KB page there held a key typed during it (worst echo
            // on a relay 362 ms, 966 ms with the page on the lane). When the link has ranked
            // streams (cmux#80088) the first is the open chat's and the second the media's.
            // `devswitch.chief.media` = "off": one channel, as before.
            let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: ChiefDaemonBackend.channelArgs)
            let client = ChiefDaemonBackend.client(on: channel)
            let bytesChannel = UserDefaults.standard.string(forKey: "devswitch.chief.media") == "off"
                ? nil : ChiefDaemonBackend.bytesChannel(on: link)
            let probe = try await client.request("conversation-list", params: [:])
            let object = try? JSONSerialization.jsonObject(with: probe) as? [String: Any]
            if object?["ok"] as? Bool == false {
                await channel.close(code: "eof", reason: "chief unavailable")
                offline(String(localized: "Chief on this Mac: \(object?["error"] as? String ?? "unavailable")"))
                return
            }
            // Home shows this Mac's Home list (its owner's `home-inbox`), on a channel of its own.
            if current() {
                let macID = owner.macID
                Task { await MacHomeFeed.shared.connect(link: link, macID: macID) }
            }
            let conversations = (object?["data"] as? [String: Any])?["conversations"] as? [[String: Any]] ?? []
            let identity = ChiefIdentity.standard
            // The Chief conversation this answer names: the backend starts from it, where it asked
            // for the same list again before its first line.
            let chiefConversation = ChiefDaemonBackend.chiefConversation(in: conversations, identity: identity)
            guard let chiefConversation else {
                await channel.close(code: "eof", reason: "chief not started")
                offline(ChiefDaemonBackend.notStarted)
                return
            }
            guard current() else {
                await channel.close(code: "eof", reason: "link replaced")
                if chiefLink == ObjectIdentifier(link as AnyObject) { chiefLink = nil }
                return
            }
            session.status = nil
            // Answers to Chief's questions sign with this phone's approval key.
            session.answerSigner = { [weak self] in self?.chiefAnswerSigner() }
            // Its pictures are kept on disk for this account and Mac: the next launch reads none again.
            session.use(ChiefDaemonBackend(client: client, conversationID: chiefConversation,
                                           keptScope: ChiefAttachmentBytes.scope(accountID: userID, macID: owner.macID),
                                           bytesChannel: bytesChannel, shown: .on(link)))
            chiefLive = true
            chiefStatus = nil
        } catch {
            // An older hostd without the `chief` service closes it as unknown.
            let reason = LinkController.reason(error)
            log.info("chief channel refused: \(reason, privacy: .public)")
            offline(Self.chiefRefusal(reason, macName: owner.name))
        }
    }

    /// Try Again on Chief's unavailable bar: the Chief channel again, on the link of
    /// Chief's Mac that is up now. Without one, the bar says so.
    func retryChief() {
        // One open at a time: the one running now ends the try.
        guard !chiefStarting else { return }
        guard let owner = chiefHome().flatMap({ sessions[$0] }), let link = owner.servedLink else {
            ChiefSession.shared.status = String(localized: "Your Mac isn't connected. Chief comes back when it is.")
            return
        }
        // Try Again opens it again, on the same link too.
        chiefLink = nil
        Task { [weak self] in await self?.startChief(link, on: owner) }
    }

    /// The bar's sentence for a refused `chief` channel. hostd's own text
    /// ("cmux-tui session chief: No such file or directory") is for the log.
    static func chiefRefusal(_ reason: String, macName: String?) -> String {
        let mac = macName ?? String(localized: "your Mac")
        if reason.contains("unknown_service") || reason.contains("no service chief") {
            return String(localized: "This Mac's cmux is too old for Chief on \(CmuxMobileDevice.name). Update cmux on the Mac.")
        }
        // hostd closes the channel when the owner's socket is missing ("daemon channel closed").
        if reason.contains("No such file") || reason.contains("not set up") || reason.contains("Connection refused")
            || reason.contains("channel closed") {
            return String(localized: "Chief isn't running on \(mac). Open cmux on the Mac to start it, then try again.")
        }
        return String(localized: "Can't reach Chief on \(mac) right now (\(reason)).")
    }

    // MARK: Trees and the Feed

    /// Whether a chat store built on session `built` is stale for the tree's `listed` session. Only
    /// a session the tree names and that differs: a tab missing from one publish (a reconnect's
    /// partial resync) lists none, and dropping the store then resets the transcript's scroll place.
    nonisolated static func chatSessionChanged(built: String?, listed: String?) -> Bool {
        guard let listed else { return false }
        return listed != built
    }

    private func apply(_ tree: DaemonTree, session: MacSession) {
        let macID = session.macID
        guard sessions[macID] === session else { return }
        session.tree = tree
        terminalsListed(tree, session: session)
        // A chat opened before its tab had a session (a new chat the Mac
        // started later, or a tab shown from the list before the tree came)
        // was built unbound and cached; rebuild it on the bound session.
        for (key, used) in sourcedSessions where (used.macID == macID || used.macID.isEmpty)
            && (Self.chatSessionChanged(built: used.session, listed: tree.agentTabs[used.tabID]?.session) || used.provisional) {
            // A store built without its Mac (macID empty) is rebuilt when any Mac's tab changes.
            if used.macID.isEmpty, tree.agentTabs[used.tabID] == nil { continue }
            sourcedSessions[key] = nil
            // A provisional chat on the session the tree names stays: its source is the one the
            // rebuilt store gets (`AcpmuxHub.source` keeps one per session), so nothing redraws.
            if used.provisional, let bound = used.session, tree.agentTabs[used.tabID]?.session == bound {
                sourcedSessions[key] = (tabID: used.tabID, macID: used.macID, session: bound, provisional: false)
                continue
            }
            AgentSessionDirectory.shared.invalidate(id: used.tabID, macID: used.macID)
        }
        store.replaceWorkspaces(macID: macID, with: tree.workspaces)
        store.handleMacData(.received(count: tree.workspaces.count), macID: macID)
        // Rows of tabs and workspaces closed on the Mac or on this phone leave the Feed.
        feedStore.setOpenTabs(FeedOpenTabs(tree: tree), macID: macID)
        session.fedData = true
        // Streamed browser tabs of workspaces closed on the Mac go: a redial
        // must not open them again (transport-verify-20261019.md defect 7).
        // This phone's pending workspaces keep theirs.
        let liveTabs = sessions.values.reduce(into: Set<String>()) { tabs, other in tabs.formUnion(other.tree?.surfaces.keys ?? [:].keys) }
        StreamedBrowserDirectory.shared.retain(tabs: liveTabs.union(store.workspaces.flatMap { $0.tabStubs.map(\.id) }))
        // New browser tabs of this Mac open on the phone or stream, as the person's rule says.
        // Only a workspace with a browser tab has its tabs read (the rest may wait on disk).
        let browserTabs = tree.workspaces.flatMap { workspace in
            workspace.tabStubs.contains { $0.kind == .browser } ? workspace.tabs.filter { $0.kind == .browser } : []
        }
        // Each tab's `tab_` resource id: a tab the Mac restored after a restart (a new
        // surface id) is the same tab, never a new one to place again.
        StreamedBrowserDirectory.shared.listed(
            macID: macID, browserTabs: browserTabs.map { (id: $0.id, url: $0.url) },
            resources: browserTabs.reduce(into: [:]) { ids, tab in ids[tab.id] = tab.linkIDs?.tab })
        ConnectTimeline.shared.mark("workspaces_live", detail: "\(tree.workspaces.count) workspaces")
        // The one place a cold load's part becomes the whole list (both marks clear below). The
        // tree is whole by its read (`WorkspaceSync.bind`'s "whole list" line names which); this
        // line names the step, so a part ever published as the list is found in one log.
        if session.showsFirstRows || store.macListPartial.contains(macID) {
            log.notice("list whole after part: mac=\(macID, privacy: .public) rows=\(tree.workspaces.count, privacy: .public) phase=\(String(describing: self.store.macDataPhase(macID)), privacy: .public) line=\(session.workspaces.daemon != nil, privacy: .public) first_rows=\(session.showsFirstRows, privacy: .public) resume_rows=\(session.workspaces.listResume?.count ?? 0, privacy: .public)")
        }
        session.showsFirstRows = false
        store.setMacListPartial(false, macID: macID)
        noteListReading(session, false)
        // Paced: a Mac whose workspaces come and go many times a second lists whole each time.
        scheduleSnapshotSave(paced: true)
        // History items name their workspace and tab once the tree places their session.
        if session.acpmux.isReady { session.feed.hydrate(Array(session.acpmux.sessions.values)) }
        session.terminalFeed.treeChanged(tree, macID: macID, connection: session.workspaces.connectionSerial)
    }

    /// One write per main-queue turn, however many items a burst changed.
    func scheduleFeedSave(_ archive: FeedArchive) {
        guard !feedSavePending else { return }
        feedSavePending = true
        Task { @MainActor [weak self] in
            guard let self, !stopped else { return }
            feedSavePending = false
            // Encoded and written off the main thread (a save per change dropped frames while scrolling).
            // The Feed's newest, at any depth (`newestRows`: the window's top rows, or the head while
            // the reader is deep in history), as the archive always kept.
            archive.saveInBackground(feedStore.newestRows)
        }
    }

    /// Where an acpmux session lives (acpmux session ids are unique across Macs).
    func place(sessionID: String) -> LiveFeed.Place? {
        if let place = focused.place(sessionID: sessionID) { return place }
        for session in sessions.values where session !== focused {
            if let place = session.place(sessionID: sessionID) { return place }
        }
        return nil
    }

    // MARK: Status and banner (SPEC 7.4)

    /// Feeds a Mac's data and connection state from its link phase.
    private func updateMacState(_ session: MacSession) {
        let macID = session.macID
        guard !macID.isEmpty, sessions[macID] === session else { return }
        // A link that went down ends the read, unless it is only redialing under a part of the list
        // within the redial's quiet grace (a missed probe redials, its standby kept): that part is
        // still not the list, and its read goes on once the link answers (the rig, 2026-12-08:
        // "Updating…" went at a probe's redial, 4.5 s before the list was whole). Past the grace the
        // Mac says Offline, and "Updating…" beside it would be a lie (`redialQuietEnded` looks again).
        switch session.link.phase {
        case .connected: break
        case .connecting, .waiting:
            if !session.showsFirstRows || reconnectQuietLeft(session, now: instants.now()) == .zero {
                noteListReading(session, false)
            }
        case .idle, .macOffline, .signedOut: noteListReading(session, false)
        }
        switch session.link.phase {
        case .idle:
            // The link closed (idle, or the Mac left the policy): the list on
            // screen is last-known data, quietly (no "Can't connect").
            guard session.fedData || store.macConnection[macID] != nil else { return }
            session.fedData = false
            // An offline Mac stays "offline", not plain last-known data.
            if store.macData[macID]?.link != .offline { store.handleMacData(.disconnected(at: Date()), macID: macID) }
            store.macConnection[macID] = nil
        case .macOffline:
            store.handleMacData(.offline, macID: macID)
            store.macConnection[macID] = nil
        case .signedOut:
            // The list on screen stays (last-known data); nothing reconnects.
            store.handleMacData(.failed("Signed out"), macID: macID)
            store.macConnection[macID] = .failed("Signed out")
        case .connecting:
            // A redial of a Mac this phone was linked to keeps the list as it was, live and not
            // dimmed, for the banner's grace, as the header line does (`reconnectQuietLeft`): the
            // redial or the link kept beside it is back well within it. When it ends with the link
            // still down, `redialQuietEnded` says it.
            guard reconnectQuietLeft(session, now: instants.now()) == .zero else { return }
            if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
            store.handleMacData(.connecting, macID: macID)
            if store.macConnection[macID] == nil || store.macConnection[macID] == .connected {
                store.macConnection[macID] = .connecting
            }
        case .connected:
            // The link is back under a part of the list: the part is still not the list, and its
            // read goes on on this link (the bind that follows, or the read the kept link never
            // stopped). Said here, in the step that takes "Reconnecting…" away, so nothing passes
            // with the part on screen and no notice (pair G1, 2026-12-15: up to 1.36 s with 128 of
            // 1,001 rows and no toast, until the bind said it). Only as the link comes back: a
            // part failed with Retry on a link that stayed up keeps its Retry.
            if store.macConnection[macID] != .connected, session.showsFirstRows || store.macListPartial.contains(macID) {
                noteListReading(session, true)
            }
            store.macConnection[macID] = .connected
            endOfflineHold(macID)
            // Every Mac's, not only the focused one's (`updateBanner`): its redial's grace needs it.
            connectedMacIDs.insert(macID)
        case .waiting:
            guard reconnectQuietLeft(session, now: instants.now()) == .zero else { return }
            // Last-known now, if the grace above kept it live (else `.connecting` already did).
            if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
            holdOffline(macID)
            store.macConnection[macID] = .failed("Offline")
        }
        scheduleSnapshotSave()
    }

    /// The link kept beside a redial answered first and is the link again (``LinkController/LinkSignal/kept``):
    /// its channels never closed, so a list it served that went last-known meanwhile (the redial
    /// outlasted the grace) is its live list again. Before, it read "Updating…", dimmed, until the
    /// Mac's next change (ios-link-stability soak, 2026-12-05: three minutes after a return).
    func linkKept(_ session: MacSession) {
        let macID = session.macID
        guard sessions[macID] === session, let link = session.currentLink, session.servedLink === link,
              session.workspaces.daemon != nil, !session.workspacesLost,
              let data = store.macData[macID], case .cache = data.source else { return }
        store.handleMacData(.received(count: data.count), macID: macID)
        // The kept channel can make a complete cached list live again without publishing a new
        // tree. Clear the read marker here too, otherwise Workspaces stays in its Updating… state
        // until the Mac sends another change. A partial list keeps the marker because
        // `listWhole` still sees `showsFirstRows`.
        noteListReading(session, false)
    }

    /// A Mac's terminal tabs say it is offline once its link has been down
    /// for a bounded time, or at once when presence says so (T-LIFE-13:
    /// offline label ≤ 5 s), never "Reattaching…" for 20 minutes (D4).
    private func updateTerminalsOffline(_ session: MacSession) {
        let phase = session.link.phase
        let now = instants.now()
        noteLinkDown(session, now: now)
        let down = session.linkDownSince.map { now - $0 } ?? .zero
        // A closed (idle) link cannot reattach: its terminals say so until it opens again.
        // Not while the team is still starting (a cold launch before its first list):
        // nothing has dialed yet, so nothing has failed.
        let offline = (phase == .idle && registeredTeamID != nil) || phase.showsTerminalsOffline(notConnectedFor: down)
        session.terminalsOffline = offline
        session.terminals.removeAll { $0.session == nil }
        for terminal in session.terminals { terminal.session?.setMacOffline(offline) }
        session.offlineTask?.cancel()
        session.offlineTask = nil
        guard !offline, session.linkDownSince != nil, down < LinkMachine.Phase.offlineAfter * 2 else { return }
        // Look again when the next bound is reached (a retry or redial, then a first dial's longer one).
        let wait = (down < LinkMachine.Phase.offlineAfter ? LinkMachine.Phase.offlineAfter : LinkMachine.Phase.offlineAfter * 2) - down
        session.offlineTask = Task { [weak self, weak session] in
            guard let clock = self?.clock else { return }
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self, let session else { return }
            self.updateTerminalsOffline(session)
        }
    }

    /// How much longer a redial of a Mac this phone was linked to keeps its header line at
    /// "Connected" (zero: not in the quiet). The banner's grace (``LinkNoticeGrace/delay``,
    /// ``updateBanner(_:)``), so the header and the banner turn together. A redial lands well
    /// within it (a dial takes 0.1 to 0.6 s; a standby that answers again, 1.25 s); before
    /// this the header said "Reconnecting…" then "Connected" on every return to the app
    /// (ios-link-stability).
    func reconnectQuietLeft(_ session: MacSession, now: ContinuousClock.Instant) -> Duration {
        guard session.link.phase.isRedialing, let macID = session.link.target?.macID, connectedMacIDs.contains(macID),
              let since = session.linkDownSince else { return .zero }
        return LinkNoticeGrace.remaining(downFor: now - since)
    }

    /// Every Mac's header line, and a look again when the first redial quiet ends.
    func updateLinkStatus() {
        let status = statusLines()
        if status != store.macLinkStatus { store.macLinkStatus = status }
        linkStatusTask?.cancel()
        linkStatusTask = nil
        let now = instants.now()
        let next = sessions.values.map { reconnectQuietLeft($0, now: now) }.filter { $0 > .zero }.min()
        guard let next else { return }
        linkStatusTask = Task { [weak self, clock] in
            do { try await clock.sleep(for: next) } catch { return }
            self?.redialQuietEnded()
        }
    }

    /// A redial's grace ended: a Mac still redialing has its list and header line say so now.
    private func redialQuietEnded() {
        for session in sessions.values where session.link.phase.isRedialing { updateMacState(session) }
        updateLinkStatus()
    }

    /// When the link went down: nil while it is up or closed, else the first look that saw it down.
    private func noteLinkDown(_ session: MacSession, now: ContinuousClock.Instant) {
        let phase = session.link.phase
        if phase.isConnected || phase == .idle {
            session.linkDownSince = nil
        } else if session.linkDownSince == nil {
            session.linkDownSince = now
        }
    }

    /// One line per linked Mac for its section header and Settings.
    private func statusLines() -> [String: String] {
        var status: [String: String] = [:]
        let now = instants.now()
        for session in sessions.values {
            guard let target = session.link.target else { continue }
            // What blocks the link shows once it has been down for the shared quiet bound
            // (``QuietStatusGate/threshold``); before that the line is the usual one.
            let quietOver = session.linkDownSince.map { now - $0 >= QuietStatusGate.threshold } ?? false
            let block = quietOver ? session.link.networkBlock : nil
            // A redial of a Mac this phone was linked to keeps its last line for the banner's grace.
            let phase: LinkMachine.Phase = reconnectQuietLeft(session, now: now) > .zero
                ? .connected(session.link.transport, .noPath, rttMillis: nil) : session.link.phase
            guard let line = phase.statusLine(macName: target.name, media: session.link.media,
                                              block: block) else { continue }
            // Keep the section header actionable and calm. Raw acpmux/daemon
            // failures belong in diagnostics, never in the normal status line.
            // The link is up but the Mac's host refuses its workspace list: its words, never "Connected".
            let shown = session.link.phase.isConnected ? store.workspacesRefusalNow(target.macID)?.statusLine ?? line : line
            status[target.macID] = session.outdated ? "\(shown) · Update cmux on this Mac" : shown
        }
        return status
    }

    private func updateDiagnostics(_ session: MacSession) {
        guard sessions[session.macID] === session else { return }
        guard session.link.phase != .idle else {
            if store.macLinkDiagnostics.removeValue(forKey: session.macID) != nil { return }
            return
        }
        var parts = [session.link.phase.diagnosticLine(macName: session.name, media: session.link.media,
                                                       block: session.link.networkBlock)]
        if let error = session.chatsError { parts.append("Chats: \(error)") }
        if let error = session.daemonError ?? session.workspaces.lastError { parts.append("Workspaces: \(error)") }
        let detail = parts.compactMap { $0 }.joined(separator: "\n")
        let value = detail.isEmpty ? nil : detail
        if store.macLinkDiagnostics[session.macID] != value { store.macLinkDiagnostics[session.macID] = value }
    }

    func phaseChanged(_ session: MacSession) {
        // First: the list's and the header's redial grace count from it.
        noteLinkDown(session, now: instants.now())
        updateDiagnostics(session)
        updateMacState(session)
        workspacesLinkBack(session)
        wakeWorkspacesRefusalRetry(session)
        updateTerminalsOffline(session)
        updateLinkStatus()
        // The banner speaks for the focused Mac only: another Mac's link
        // shows in its own section header.
        guard session === focused else { return }
        updateBanner(session)
        refocusIfFocusedLinkLost(session)
    }

    /// The focused Mac's banner for its link's phase. A reconnect the link keeps trying
    /// ("Connecting…", "Reconnecting…", ``ConnectionBannerState/waitsOutGrace``) shows only once the
    /// link has been down for ``LinkNoticeGrace/delay``, so a Mac app restart that links again in
    /// 2-3 s shows nothing, not even "Connected" (Aziz, 2026-12-04). A hard failure (the Mac offline
    /// or signed out, a refusal), a banner already up and a Retry the person tapped show at once.
    func updateBanner(_ session: MacSession) {
        let phase = session.link.phase
        bannerTask?.cancel()
        bannerTask = nil
        let name = session.link.target?.name ?? "Mac"
        if SessionTimeline.shared.isOn { SessionTimeline.shared.setCause("banner", LinkBannerTimeline.cause(phase, macID: session.macID)) }
        let next: ConnectionBannerState?
        switch phase {
        case .idle:
            next = nil
        case .macOffline:
            next = .macOffline(name, identity: session.macID, why: offlineWhy(session.macID))
        case .signedOut:
            next = .signedOut
        case .connected:
            // The link is up, but the Mac's host refuses the list: the top toast says why the rows stay dimmed, over
            // cached rows too, in place of "Updating…" (the rig on aeb333fe: dimmed rows with nothing said).
            if let refusal = store.workspacesRefusalNow(session.macID) {
                banner = Self.refusalBanner(refusal, macName: name, macID: session.macID)
                everConnected = true
                if let macID = session.link.target?.macID { connectedMacIDs.insert(macID) }
                return
            }
            if everConnected, banner != nil, banner != .connected {
                banner = .connected
                bannerTask = Task { [weak self, clock] in
                    do { try await clock.sleep(for: .milliseconds(1500)) } catch { return }
                    self?.banner = nil
                }
            } else {
                banner = nil
            }
            everConnected = true
            if let macID = session.link.target?.macID { connectedMacIDs.insert(macID) }
            return
        case .connecting(_, let attempt):
            if attempt == 1, !everConnected {
                next = .connecting(to: name, identity: session.macID)
            } else {
                next = .reconnecting(to: name, identity: session.macID)
            }
        case .waiting(let transport, let attempt, let reason, _):
            next = Self.waitingBanner(
                macName: name, transport: transport, reason: reason, attempt: attempt,
                wasConnected: session.link.target.map { connectedMacIDs.contains($0.macID) } ?? false,
                relayAvailable: relayAvailable, identity: session.macID, why: offlineWhy(session.macID))
        }
        if let next, next.waitsOutGrace, banner == nil || banner == .connected, let since = session.linkDownSince {
            let wait = LinkNoticeGrace.remaining(downFor: instants.now() - since)
            if wait > .zero {
                // Down for less than the grace: nothing yet (a "Connected" from the last
                // reconnect goes too); look again when it ends.
                banner = nil
                bannerTask = Task { [weak self, weak session, clock] in
                    do { try await clock.sleep(for: wait) } catch { return }
                    guard let self, let session, session === self.focused else { return }
                    self.updateBanner(session)
                }
                return
            }
        }
        banner = next
    }

    /// The banner's words for an offline Mac that said why it went (``MacOfflineReason``), else nil ("Offline").
    func offlineWhy(_ macID: String) -> (text: String, symbol: String)? {
        let reason = store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.offlineReason
        return reason.map { ($0.detail, $0.symbol) }
    }

    /// Redial attempts after a lost link that still read "Reconnecting"
    /// (about the first half minute of the backoff); later ones say why.
    nonisolated static let reconnectingAttempts = 6

    /// The banner while a redial waits out its backoff. An offline Mac is not
    /// a connection failure. A Mac a link was connected to is being
    /// reconnected (the machine keeps retrying), so a lost link reads
    /// "Reconnecting", not "Can't reach", which reads as giving up, for the
    /// first `reconnectingAttempts` attempts. Longer failures offer a retry;
    /// transport and relay details stay in Settings diagnostics.
    nonisolated static func waitingBanner(macName: String, transport _: CmuxMobileTransport.TransportKind, reason: String,
                                          attempt: Int, wasConnected: Bool,
                                          relayAvailable _: Bool?, identity: String? = nil,
                                          why: (text: String, symbol: String)? = nil) -> ConnectionBannerState {
        if reason == LinkController.reason(LinkError(code: "offline", message: "")) {
            return .macOffline(macName, identity: identity, why: why)
        }
        if wasConnected, attempt <= reconnectingAttempts {
            return .reconnecting(to: macName, identity: identity)
        }
        return .connectionFailed.identified(identity)
    }
}

/// The Feed's answers go to the Mac whose agent asked, over that Mac's own
/// link, whichever Mac is chosen: each Mac's `LiveFeed` knows its own asks.
/// A Mac whose link is idle (or still opening) is linked on demand and
/// answered once its chats are ready. Pull to refresh reads every linked Mac.
@MainActor
final class MultiMacFeedActions: FeedActions {
    private weak var coordinator: LiveCoordinator?
    /// The coordinator, for the terminal-question answers (`MultiMacFeedActions+Terminal.swift`).
    var coordinatorForTerminal: LiveCoordinator? { coordinator }
    /// How long an answer waits for its Mac's link and chats to open.
    var linkTimeout: Duration = .seconds(20)

    /// Why an answer could not be sent (shown under the card; the ask stays open).
    struct Unsent: Error, Equatable {
        let message: String
    }

    init(coordinator: LiveCoordinator) {
        self.coordinator = coordinator
    }

    private var feeds: [LiveFeed] {
        guard let coordinator else { return [] }
        return [coordinator.focused.feed] + coordinator.sessions.values.filter { $0 !== coordinator.focused }.map(\.feed)
    }

    /// The Mac `item` came from: its own tag, else the Mac whose feed holds the
    /// ask, else the Mac that lists its workspace. Never the chosen Mac by default.
    func macID(of item: FeedItem) -> String? {
        guard let coordinator else { return nil }
        if let macID = item.macID, !macID.isEmpty { return macID }
        if let owner = coordinator.sessions.values.first(where: { $0.feed.owns(item.id) }) { return owner.macID }
        let macID = coordinator.store.workspace(id: item.workspaceID)?.macID
        return macID?.isEmpty == false ? macID : nil
    }

    /// The feed that answers `item`, on its Mac's ready link: an idle link opens,
    /// and an ask the feed has not read on this link is read again first.
    private func owner(_ item: FeedItem) async throws -> LiveFeed {
        guard let coordinator, let macID = macID(of: item) else {
            throw Unsent(message: FeedStore.notConnectedMessage)
        }
        let name = coordinator.store.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? "your Mac"
        guard coordinator.canLink(macID: macID) else {
            throw Unsent(message: "Only the owner of \(name) can answer from a phone. Nothing was sent.")
        }
        // Opens the Mac's link if it was idle, and keeps it (it is recent now)
        // while the answer goes out.
        coordinator.touch(macID)
        guard let session = coordinator.sessions[macID] else {
            throw Unsent(message: "\(name) is offline. Nothing was sent.")
        }
        guard await session.acpmux.waitUntilReady(timeout: linkTimeout, clock: coordinator.clock) else {
            throw Unsent(message: "Couldn't connect to \(name). Nothing was sent.")
        }
        if !session.feed.owns(item.id) { try await session.feed.refresh() }
        // The Mac no longer has the ask: it was answered on the Mac or elsewhere.
        guard session.feed.owns(item.id) else {
            throw AcpmuxConnection.RPCError(code: 0, message: "no pending permission \(item.id)", reason: nil)
        }
        return session.feed
    }

    /// Reads every linked Mac's Feed. Fails only when no Mac could be read.
    func refresh() async throws {
        let ready = feeds.filter { $0.hub?.isReady == true }
        guard !ready.isEmpty else {
            // Nothing linked: the focused Mac's feed says why (and reads terminal events).
            try await coordinator?.focused.feed.refresh()
            return
        }
        var firstError: (any Error)?
        var refreshed = false
        for feed in ready {
            do {
                try await feed.refresh()
                refreshed = true
            } catch {
                firstError = firstError ?? error
            }
        }
        if !refreshed, let firstError { throw firstError }
    }

    func answer(_ item: FeedItem, question: AgentQuestion, with answer: AgentQuestionAnswer) async throws {
        if item.opensTerminal { return try await terminalOwner(item).answer(item, question: question, with: answer) }
        try await owner(item).answer(item, question: question, with: answer)
    }

    func decline(_ item: FeedItem, question: AgentQuestion) async throws {
        if item.opensTerminal { return try await terminalOwner(item).decline(item, question: question) }
        try await owner(item).decline(item, question: question)
    }

    func respond(_ item: FeedItem, request: ACPPermissionRequest, option: ACPPermissionOption) async throws {
        if item.opensTerminal { return try await terminalOwner(item).respond(item, request: request, option: option) }
        try await owner(item).respond(item, request: request, option: option)
    }

    func message(for error: any Error) -> String {
        if let unsent = error as? Unsent { return unsent.message }
        if let refused = error as? TerminalFeed.QuestionRefused { return refused.message }
        return AcpmuxSessionSource.message(error)
    }

    func isAlreadyAnswered(_ error: any Error) -> Bool {
        guard let error = error as? AcpmuxConnection.RPCError else { return false }
        return error.message.hasPrefix("no pending permission")
    }
}

// MARK: Connectivity incidents

extension LiveCoordinator {
    /// A link phase as the incident detector reads it.
    nonisolated static func incidentState(_ phase: LinkMachine.Phase) -> ConnectivityIncidentDetector.LinkState {
        switch phase {
        case .idle: .notWanted(.linkClosed)
        case .macOffline: .notWanted(.macOffline)
        case .signedOut: .notWanted(.signedOut)
        case .connecting(let transport, _): .trying(transport: transport.rawValue, reason: nil, newDial: true)
        case .waiting(let transport, _, let reason, _): .trying(transport: transport.rawValue, reason: reason, newDial: false)
        case .connected(let transport, _, _): .connected(transport: transport.rawValue)
        }
    }

    /// A connected link's path as the connection ledger reads it (`LinkPathKind`'s raw value).
    nonisolated static func ledgerPath(_ phase: LinkMachine.Phase) -> String? {
        if case .connected(_, let path, _) = phase { return path.rawValue }
        return nil
    }

    /// The kind of network a path description names (`en0,pdp_ip0 via …`): its preferred interface.
    nonisolated static func networkKind(_ path: String) -> String {
        let first = path.split(separator: " ").first.map(String.init)?.split(separator: ",").first.map(String.init) ?? ""
        if first.hasPrefix("pdp_ip") { return "cellular" }
        if first.hasPrefix("en") { return "wifi" }
        return "other"
    }

    /// The developer network simulations that are on, as reports name them.
    nonisolated static func simulations(relayOnly: Bool, blockUDP: Bool) -> [String] {
        (relayOnly ? ["relay_only"] : []) + (blockUDP ? ["block_udp"] : [])
    }
}
#endif
