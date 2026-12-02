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
import CmuxMobileTerminal
import CmuxMobileTransport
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
                self.incidents.link(macID: session.macID, name: session.name, Self.incidentState(phase))
            case .dropped(let reason):
                self.incidents.dropped(macID: session.macID, reason: reason)
            case .dialFailed(let reason):
                self.incidents.dialFailed(macID: session.macID, reason: reason)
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
        session.link.prepare = { link, _ in
            await Self.prepareLink(link, pairing: pairing, macID: macID, deviceID: deviceID, deviceName: deviceName)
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
        #if canImport(CmuxMobileLinkFFI)
        // Typed keys are held and sent once under a key (`TerminalKeyOutbox`): a stalled or
        // redialing link delays them (up to the keyboard's 10 s hold) and past it they are
        // reported not sent or maybe sent, never dropped.
        session.terminalKeys.connection = { [weak session] in
            guard let session, session.workspaces.daemon != nil else { return nil }
            return session.workspaces.connectionSerial
        }
        session.terminalKeys.request = { [weak session] command, params, connection, deadline in
            // Never another connection's channel.
            guard let session, session.workspaces.connectionSerial == connection, let client = session.workspaces.daemon else {
                throw LinkError(code: "no-link", message: "Not connected to the Mac")
            }
            // Only bytes cross to the client's actor; it decodes them there (Swift 6 `sending`).
            return try await client.request(command, json: params, deadline: deadline)
        }
        session.terminalFeed.type = { [weak session] surface, bytes, connection in
            guard let session else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            try await session.terminalKeys.type(surface: surface, bytes: bytes, connection: connection)
        }
        #else
        session.terminalFeed.type = { [weak session] surface, bytes, connection in
            guard let session, session.workspaces.connectionSerial == connection, let client = session.workspaces.daemon else {
                throw LinkError(code: "no-link", message: "Not connected to the Mac")
            }
            _ = try WorkspaceSync.check(try await client.request("send", params: ["surface": surface, "bytes": bytes.base64EncodedString()]))
        }
        #endif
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
        session.workspaces.onRows = { [weak self, weak session] tree, ids, agentChanged in
            guard let self, let session, self.sessions[session.macID] === session else { return }
            session.tree = tree
            self.store.updateWorkspaces(macID: session.macID, rows: tree.workspaces.filter { ids.contains($0.id) })
            // A tab closed inside a workspace: its Feed rows go.
            self.feedStore.setOpenTabs(FeedOpenTabs(tree: tree), macID: session.macID)
            if agentChanged {
                session.terminalFeed.treeChanged(tree, macID: session.macID,
                                                connection: session.workspaces.connectionSerial, changedWorkspaceIDs: ids)
            } else {
                session.terminalFeed.updateTreeMetadata(tree)
            }
            self.scheduleSnapshotSave()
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
        let outputMac = session.macID
        session.workspaces.onTerminalOutput = { [weak self] tab in self?.onTerminalOutput?(tab, outputMac) }
        session.acpmux.onWatchEvent = { [weak self, weak session] event in
            guard let session else { return }
            let hub = session.acpmux
            // The chats are ready the moment the list is in, which is before `bind` returns (it
            // still seeds the pending prompts): a failure the bind before left says nothing from
            // here on, not only once this bind returns (#46669's follow made that gap a read).
            if hub.isReady, session.chatsError != nil {
                session.chatsError = nil
                self?.phaseChanged(session)
            }
            session.feed.handle(event, sessions: hub.sessions)
            // One chat's event updates that chat's entries; only a whole list rebuilds them (each
            // event used to rebuild both maps over every chat on the main actor: about 30,000
            // dictionary operations per event at 10,000 chats, 4 events a second). The rows are
            // mapped once a display frame, however many events the frame brought.
            switch event {
            case .sessionsLoaded:
                session.schedulePendingSync()
            case .sessionChanged(let changed, _, _):
                session.schedulePendingSync(chats: [changed.id])
            case .sessionsChanged(let followed):
                session.schedulePendingSync(chats: Set(followed.changed.keys).union(followed.gone))
            case .permissionPending(let id, _, _), .permissionResolved(let id):
                session.schedulePendingSync(chats: [id])
            }
        }
        session.creation.capabilities = { [weak self] mac in self?.store.macCapabilities[mac] }
        observe(session)
    }

    private func observe(_ session: MacSession) {
        // What a change is compared against, read in the same main-actor turn as the tracking
        // below (so the same values): onChange cannot use the tracking's own result, which is
        // still being declared when the closure is written.
        let seen = session.link.phase, seenMedia = session.link.media
        withObservationTracking {
            _ = (session.link.phase, session.link.media)
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.sessions[session.macID] === session else { return }
                // A pong: only the round trip changed (every 2.5 to 10 s on a link that is up,
                // a new number each time over LTE). Only the diagnostics line shows it; the
                // Mac's state, status, banner and saved list are what they were. Running the
                // whole update wrote the store's connection state each time, which re-ran the
                // workspace list, the open workspace's tabs and the saved-list rebuild on the
                // main thread while the person typed: the "lag spikes in intervals" over LTE.
                if session.link.media == seenMedia, session.link.phase.differsOnlyInRoundTrip(from: seen) {
                    self.updateDiagnostics(session)
                } else {
                    self.phaseChanged(session)
                }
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
        // A link up is progress for every wait on this Mac (a reply waiting for it, held keys).
        if link != nil { session.progress.progressed() }
        session.servedLink = nil
        session.pairingGate = nil
        // A new link pairs from the start: the old link's retry ends, the backoff starts over.
        session.pairingRetry?.cancel()
        session.pairingRetry = nil
        session.pairingRetries = 0
        // The old link's rebind ends with it: a loss on the new link starts its own (review M2:
        // the old loop, still stored, turned the new link's loss away and then ended).
        endWorkspacesRebind(session)
        resetWorkspacesRebindTries(session)
        session.workspacesLost = false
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
            if chiefMacID == macID { chiefOffline() }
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
                                        deviceName: String) async -> PreparedLink {
        let auth = await pairing?.open(link: link, macID: macID)
        ConnectTimeline.shared.mark("pairing_opened")
        do {
            let channel = try await link.openChannel(service: "daemon", args: [:])
            ConnectTimeline.shared.mark("daemon_channel_open")
            let firstWindow = ListFirstWindow.honors(macID, defaults: .standard)
            return PreparedLink(auth: auth, daemon: .success(await WorkspaceSync.prepare(channel, deviceID: deviceID, deviceName: deviceName,
                                                                                         firstWindow: firstWindow, macID: macID)))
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
        session.progress.progressed()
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
        let chats = Task { [weak self] in await self?.bindChats(session, link, passed: passed) }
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
        // Served: allowed, also by a Mac that predates pairing or a phone without keys.
        if macAccess[macID] != .allowed { macAccess[macID] = .allowed }
        session.progress.progressed()  // paired: the link moved a step
        for relay in session.cloudChats.values { relay.bind(link) }
        #if DEBUG
        UploadProbe.start(on: link, macName: session.name)  // the pair-e2e rig's upload leg; inert without its launch argument
        #endif
        // The workspaces deadline waited while the Mac asked its person: start it again, unless the
        // list is live on a line. The store alone can read live with no line under it (review L1 of
        // #71359, round 3: a standby's line drew it and went during the prompt), and then nothing
        // would say the list never came.
        if !listLive(session) { armWorkspacesDeadline(session, link) }
        // Terminal tabs attach lazily (`terminalSession(tabID:)`), each on its
        // own `daemon` channel of this link; open ones reattach now. Input-lane
        // channels may ride another stream, so they wait for pairing here.
        // Only this Mac's terminals are its session's (PR #22555 review: another Mac's
        // would resolve their ids here, get terminal_not_found and end for good).
        session.terminals.removeAll { $0.session == nil }
        let tree = session.workspaces.tree
        for terminal in session.terminals {
            guard let terminalSession = terminal.session,
                  DaemonTerminalSession.shouldReattach(surface: terminalSession.surface, terminalID: terminalSession.terminalID, tree: tree)
            else { continue }
            terminalSession.reconnect()
        }
        // Streamed browser tabs that dropped open again on the focused Mac's link.
        StreamedBrowserDirectory.shared.linkChanged(macID: session.macID)
        // The Mac app's own Feed requests, for as long as this link lives (#33818).
        let needsYou = session.needsYou
        Task { await needsYou.read(on: link, macID: macID) }
        // The Mac's theme and wallpaper, for as long as this link lives (ask-87d30da8e5).
        let appearance = self.appearance
        Task { await appearance.read(on: link, macID: macID) }
        // An agent on the Mac drives the tabs this iPhone shows itself (RFD 0089).
        let phoneName = deviceName
        Task { await PhonePageChannel.serve(on: link, macID: macID, deviceName: phoneName) }
        #if DEBUG
        // Swift live code patches from the Mac, in cmux Dev launched by scripts/live-code/ios-device.sh.
        Task.detached(priority: .utility) { await LiveCodeLinkFeed.read(on: link) }
        #endif
        await chats.value
        guard session.currentLink === link else { return }
        // A failed chat channel is shown, not only logged.
        session.chatsError = session.acpmux.isReady ? nil : (session.acpmux.lastError ?? "chats are unavailable")
        // A failed bind on a link that stays up is tried again by itself, bounded (before, only
        // the Feed's Retry or a new link bound the chats again).
        if !session.acpmux.isReady { rebindChats(session, link) }
        phaseChanged(session)
        if session === focused { await startChief(link) }
    }

    /// Opens `link`'s `acpmux` channel and binds the chats to it, gated on `passed`.
    private func bindChats(_ session: MacSession, _ link: any MacLink, passed: Task<Bool, Never>) async {
        do {
            let channel = try await link.openChannel(service: "acpmux", args: AcpmuxConnection.channelArgs)
            // The link closed while the channel opened: nothing more on it.
            guard session.currentLink === link else {
                await channel.close(code: "eof", reason: "link replaced")
                return
            }
            await session.acpmux.bind(channel, until: { await passed.value })
            if session.acpmux.isReady { feedStore.syncState = .live }
        } catch {
            log.error("acpmux channel: \(String(describing: error), privacy: .public)")
        }
    }

    /// Binds the chats again on `link` after a failed bind: 1 s, 2 s, 4 s, 8 s, 15 s apart
    /// (`RetryBounds.chatsRebindDelay`), while `link` stays this Mac's served link and the chats
    /// are not ready. After the last the failure stays (`chatsError`) and the Feed's Retry binds.
    private func rebindChats(_ session: MacSession, _ link: any MacLink) {
        session.chatsRebind?.cancel()
        let macID = session.macID
        // task-owner: stored in `session.chatsRebind`; a newer failed bind replaces it
        session.chatsRebind = Task { [weak self, weak session, clock] in
            var attempt = 0
            while let delay = RetryBounds.chatsRebindDelay(attempt: attempt) {
                attempt += 1
                do { try await clock.sleep(for: delay) } catch { return }
                guard let self, let session, self.sessions[macID] === session, session.currentLink === link,
                      session.servedLink === link, !session.acpmux.isReady else { return }
                // Another bind under way (the Feed's Retry, a stall's recovery) is left alone.
                guard session.acpmux.lastError != nil || session.acpmux.connection == nil else { continue }
                log.info("acpmux: binding the chats again (attempt \(attempt, privacy: .public))")
                await self.bindChats(session, link, passed: Task { true })
                guard session.currentLink === link else { return }
                session.chatsError = session.acpmux.isReady ? nil : (session.acpmux.lastError ?? "chats are unavailable")
                self.phaseChanged(session)
                if session.acpmux.isReady { return }
            }
            log.error("acpmux: chats didn't bind after \(attempt, privacy: .public) tries: waiting for Retry")
        }
    }

    /// `session`'s link once its pairing passed, for channels that may overtake
    /// `auth` (the input lane rides another stream).
    func pairedLink(_ session: MacSession) async throws -> any MacLink {
        guard let link = session.servedLink else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
        if let gate = session.pairingGate, gate.link === link, !(await gate.passed.value) {
            throw LinkError(code: "unpaired", message: "This iPhone is not paired with the Mac")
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
    private func bindWorkspaces(_ session: MacSession, _ link: any MacLink, prepared: Result<WorkspaceSync.Prepared, LinkError>? = nil) {
        // A bind of its own (a link served, Retry) ends a rebind: one bind at a time, and Retry's
        // answer is said at once. A loss of this bind's channel starts a rebind again.
        endWorkspacesRebind(session)
        resetWorkspacesRebindTries(session)
        session.workspacesLost = false
        startWorkspacesBind(session, link)
        Task { [weak self] in await self?.loadWorkspaces(session, link, prepared: prepared) }
    }

    private func startWorkspacesBind(_ session: MacSession, _ link: any MacLink) {
        session.daemonError = nil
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
                let daemon = try await link.openChannel(service: "daemon", args: [:])
                ConnectTimeline.shared.mark("daemon_channel_open")
                // The link moved on, or this bind was ended (Retry, a new link), while the channel
                // opened: it never binds over the list's current channel (review M2).
                guard session.currentLink === link, !Task.isCancelled else {
                    await daemon.close(code: "eof", reason: "link replaced")
                    return
                }
                await session.workspaces.bind(daemon, macID: macID, cached: cached, owner: link)
            }
            if rebinding() { return }
            // The link may have moved on (closed, or this Mac was removed).
            if let error = session.workspaces.lastError, session.currentLink === link, !listLive(session) {
                // The link reached the Mac; cmux on it did not answer (cmux#52200).
                failWorkspaces(session, error)
            } else if session.currentLink === link, store.macFailure[macID] == .serviceDown {
                store.macFailure[macID] = nil
            }
        } catch {
            log.error("daemon channel: \(String(describing: error), privacy: .public)")
            // As after a bind: a list already live on a channel is not failed by one more open that did not.
            if session.currentLink === link, !rebinding(), !listLive(session) {
                failWorkspaces(session, LinkController.reason(error))
            }
        }
    }

    /// Whether this Mac's list is live on a channel: the store reads live and a line is bound, its setup
    /// answered (`isBound`: a line still in its setup is not one the list is live on, review L4 of #71359,
    /// round 3: a new link's setup that hangs under a list a standby drew said nothing for 210 s). A list
    /// can read live with none under it (review L1 of #71359): a standby link's line publishes a tree
    /// while a redial is under way, the redial wins, the new link's first open fails, and then the
    /// standby's line goes. Its loss is the old link's, so nothing rebinds the list. Edits stay off,
    /// and Retry only probes the link. So the bind's failure, its deadline and Retry count the list
    /// live only while a line is bound.
    private func listLive(_ session: MacSession) -> Bool {
        store.macData[session.macID]?.source == .live && session.workspaces.isBound
    }

    /// Says the Mac's list did not come: the link reached the Mac and cmux on it did not answer, with
    /// Retry over the last-known rows. A list that reads live with no line under it (`listLive`) goes
    /// last-known first, so its view says so and Retry binds it.
    private func failWorkspaces(_ session: MacSession, _ reason: String) {
        let macID = session.macID
        session.daemonError = reason
        updateDiagnostics(session)
        if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
        store.handleMacData(.failed("Offline"), macID: macID)
        store.macFailure[macID] = .serviceDown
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
        guard sessions[macID] === session, session.workspaces.daemon == nil else { return }
        guard let link = session.servedLink, session.currentLink === link, owner === link else {
            lineWentUnderAnotherLink(session)
            return
        }
        session.workspacesLost = true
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

    /// Another link's line went and left the list with none (review L2 of #71359, round 3): a standby's
    /// line that drew the list live ends after the served link's bind already failed its open, or after
    /// that bind's deadline passed while the standby still held the list. The loss is not the served
    /// link's to rebind, but the list must not keep reading live with no line, edits off, nothing
    /// binding it and no Retry: it goes last-known now, and the served link's deadline starts again, so
    /// a list that still does not come says cmux isn't answering, with Retry. A bind or a rebind under
    /// way on the served link still answers first (its own deadline, or its last try).
    private func lineWentUnderAnotherLink(_ session: MacSession) {
        let macID = session.macID
        if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
        guard session.workspacesRebind == nil, let link = session.servedLink, session.currentLink === link else { return }
        armWorkspacesDeadline(session, link)
    }

    /// A lost list whose rebind stopped because its link went down (`workspacesLost` still set, nothing
    /// said) binds again, its tries over, once that link is connected again. A missed probe's standby
    /// comes back as the same link, so no `linkChanged` binds it (review M2 at 2c70176b: the list stayed
    /// unbound, and not editable, on a link that was fine until the person tapped Retry). Asked on each
    /// phase change; a list whose last try said cmux isn't answering waits for Retry instead.
    func workspacesLinkBack(_ session: MacSession) {
        let macID = session.macID
        guard session.workspacesLost, session.workspacesRebind == nil, session.link.phase.isConnected,
              sessions[macID] === session, let link = session.servedLink, session.currentLink === link,
              session.workspaces.daemon == nil, store.macData[macID]?.source != .live else { return }
        log.info("workspaces: their link is back: binding them again")
        resetWorkspacesRebindTries(session)
        store.handleMacData(.connecting, macID: macID)
        rebindWorkspaces(session, link)
    }

    private func resetWorkspacesRebindTries(_ session: MacSession) {
        session.workspacesRebindTries = 0
        session.workspacesRebindHeldSince = nil
    }

    /// Binds the workspaces again on `link` after their channel was lost under it: soon, then 1 s,
    /// 2 s, 4 s, 8 s, 15 s apart (`RetryBounds.workspacesRebindDelay`), while `link` stays this
    /// Mac's served link and nothing else bound them. Before, nothing did while the link stayed up:
    /// the list stopped updating and every folder tap failed on the closed channel ("Couldn't
    /// expand …", 2026-11-28). A try that fails says nothing; after the last, the Mac's view says
    /// cmux on it is not answering, with Retry, over the last-known rows.
    ///
    /// A try runs only on a connected link, and lasts at most the list's own deadline
    /// (`workspacesDeadline`): on a link that stays up, the last says so within 30.25 s of waits and
    /// 10 s per try. A link that goes down ends the rebind without a word (the link's own state speaks
    /// for the Mac), and its return starts it over (`workspacesLinkBack`).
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
                    && coordinator.store.macData[macID]?.source != .live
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
                owner.workspacesRebindTries = tries + 1
                log.info("workspaces: binding again after their channel was lost (try \(tries + 1, privacy: .public))")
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
                await withTaskCancellationHandler { await attempt.value } onCancel: { attempt.cancel() }
                // Ended (a new link, Retry, the Mac's removal): the deadline now is whoever ended it's.
                guard !Task.isCancelled else { return finished() }
                owner.workspacesTimeout?.cancel()
                owner.workspacesTimeout = nil
                // Back: it is held from the step that marked it live (`onTree`), not from here.
                if coordinator.store.macData[macID]?.source == .live {
                    owner.workspacesLost = false
                    return finished()
                }
                // A try the link went down under failed for the link, not for cmux: nothing is said, and
                // the link's return starts the tries over.
                guard owner.link.phase.isConnected else { return finished() }
                lastTimedOut = attempt.isCancelled
            }
            finished()
            guard let coordinator = self, let owner = session, owns(coordinator, owner) else { return }
            log.error("workspaces: didn't bind after \(owner.workspacesRebindTries, privacy: .public) tries: waiting for Retry")
            owner.workspacesLost = false
            owner.daemonError = lastTimedOut ? Self.workspacesLate : (owner.workspaces.lastError ?? "the Mac closed the workspaces channel")
            coordinator.updateDiagnostics(owner)
            coordinator.store.handleMacData(.failed("Offline"), macID: macID)
            // The link reaches the Mac; cmux on it does not answer (cmux#52200): its view offers Retry.
            coordinator.store.macFailure[macID] = .serviceDown
        }
        session.workspacesRebind = MacSession.WorkspacesRebind(id: id, link: link, task: task)
    }

    /// Ends `session`'s rebind, if one runs: its slot clears now, so a later loss starts a new one.
    func endWorkspacesRebind(_ session: MacSession) {
        session.workspacesRebind?.task.cancel()
        session.workspacesRebind = nil
    }

    /// Fails the workspace list when `link` does not bring it in time.
    private func armWorkspacesDeadline(_ session: MacSession, _ link: any MacLink) {
        session.workspacesTimeout?.cancel()
        session.workspacesTimeout = Task { [weak self, weak session, clock] in
            do { try await clock.sleep(for: Self.workspacesDeadline) } catch { return }
            guard let self, let session, session.currentLink === link, !self.listLive(session) else { return }
            // The Mac holds the daemon channel while its person answers "Allow … to connect?"
            // on this link; pairing re-arms the deadline once it passes, and a refusal or
            // timeout fails the channel itself.
            if session.pairingState.isWaiting { return }
            // A rebind owns the list now: its try under way ends here and counts as failed, and its
            // last try says so (review M1, L4).
            if let rebind = session.workspacesRebind {
                log.error("workspaces: a try to bind them again got no answer in time")
                rebind.attempt?.cancel()
                return
            }
            log.error("workspaces did not arrive in time")
            self.failWorkspaces(session, Self.workspacesLate)
        }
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
        if session === focused, pairingState != state { pairingState = state }
        let access = access ?? MacAccess(state)
        if macAccess[session.macID] != access { macAccess[session.macID] = access }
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
        let outcome = Task.detached { await pairing.finish(auth, macID: macID, onWaiting: onWaiting) }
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
    public func terminalSession(tabID: String, programName: String, macID: String? = nil) -> DaemonTerminalSession? {
        guard let owner = session(tabID: tabID, macID: macID), let surface = owner.tree?.surfaces[tabID] else { return nil }
        // The daemon titles a shell tab with its folder; the composer says "Send to <program>".
        let program = programName.hasPrefix("/") || programName.hasPrefix("~") || programName.isEmpty ? "terminal" : programName
        let info = ["name": deviceName, "kind": "ios", "device_kind": "iphone", "device_name": deviceName, "device_id": identity.link]
        let terminalID = owner.tree?.terminals[tabID].map { $0.resourceID ?? $0.id }
        // Each open reads the Mac's session now, not the one this tab was made on: a
        // session closed and made again (a team reload) serves the same tab.
        let macID = owner.macID
        let terminal = DaemonTerminalSession(surface: surface, terminalID: terminalID, programName: program, clientInfo: info, open: { [weak self] in
            guard let link = await self?.session(macID: macID)?.servedLink else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            let channel = try await link.openChannel(service: "daemon", args: [:])
            return DaemonClient(channel: channel, eventCapacity: BoundedDaemonEventBuffer.defaultCapacity)
        }, openInput: { [weak self] in
            // Keystrokes ride the link's input lane (PROTOCOL.md "Lanes"), another stream that
            // can overtake `auth`: it opens only once pairing passed (review m6).
            guard let self, let owner = await self.session(macID: macID) else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            let link = try await self.pairedLink(owner)
            let channel = try await link.openInputChannel(service: "daemon", args: [:])
            return DaemonClient(channel: channel, eventCapacity: BoundedDaemonEventBuffer.defaultCapacity)
        })
        terminal.macName = owner.name
        terminal.scrollFramesSink = { [weak self] pan in await self?.sendScrollFrames(pan, macID: macID) }
        terminal.paintSink = { [weak self] samples, program in
            await self?.sendPaint(samples, program: program, macID: macID)
        }
        // Its channel died or went silent: the link is checked at once too.
        terminal.onLinkSuspect = { [weak self] in self?.sessions[macID]?.link.suspect() }
        // Held keys wait on the Mac link's progress, not a fixed 10 s (``DaemonTerminalSession/inputHoldLimit``).
        terminal.linkProgress = owner.progress
        owner.terminals.removeAll { $0.session == nil }
        owner.terminals.append(MacSession.WeakTerminal(session: terminal))
        // The tab dials its Mac now (a closed link opens, a cached "offline" is tried),
        // and says offline only once that link's state does: never before a dial.
        openSurface(macID: macID)
        terminal.setMacOffline(sessions[macID]?.terminalsOffline ?? false)
        return terminal
    }

    /// One terminal pan's frame times (``TerminalPanFrames``) to the Mac's `phone-frames`
    /// service, which logs them where an agent on the Mac reads them. Only a Mac that lists
    /// `phone-frames-v1`; nothing waits past 10 s, and a line that cannot go is dropped.
    /// It adds the link's last round trip, the pan's network load.
    func sendScrollFrames(_ pan: TerminalPanFrames, macID: String) async {
        guard store.macCapabilities[macID]?.contains("phone-frames-v1") == true,
              let owner = session(macID: macID), let link = owner.servedLink else { return }
        var pan = pan
        if case .connected(_, _, let rtt) = owner.link.phase { pan.rttMs = rtt.map(Int.init) }
        guard pan.line() != nil else { return }
        guard let channel = try? await LinkDeadline.run(
            timeout: .seconds(10),
            operation: { try await link.openChannel(service: "phone-frames", args: [:]) },
            onDiscard: { await $0.close(code: "eof", reason: "phone-frames expired") }
        ) else { return }
        // Encoded once the channel is open: each painted frame's age is taken as it is sent.
        guard let line = pan.line() else { await channel.close(code: "eof", reason: ""); return }
        _ = try? await LinkDeadline.run(
            timeout: .seconds(10),
            operation: { try await channel.send(line) },
            onCancel: { await channel.close(code: "eof", reason: "phone-frames expired") }
        )
        await channel.close(code: "eof", reason: "")
    }

    /// Sends painted redraws to the Mac (`phone-frames` `paint`): a few clock probes first, so
    /// hostd puts the phone's times on its clock (the probe with the shortest round trip).
    /// With the DEBUG paint-latency overlay on it reads hostd's join back (at most 2 s: a hostd
    /// from before the answer sends none) and returns it.
    @discardableResult
    func sendPaint(_ samples: [TerminalPaintTally.Sample], program: String?, macID: String) async
        -> TerminalPaintSummary? {
        guard store.macCapabilities[macID]?.contains("phone-frames-v1") == true,
              let owner = session(macID: macID), let link = owner.servedLink else { return nil }
        let wantsSummary = TerminalPaintOverlay.enabled
        let rtt: Int? = if case .connected(_, _, let measured) = owner.link.phase {
            measured.map(Int.init)
        } else {
            nil
        }
        guard let channel = try? await LinkDeadline.run(
            timeout: .seconds(10),
            operation: { try await link.openChannel(service: "phone-frames", args: [:]) },
            onDiscard: { await $0.close(code: "eof", reason: "phone-frames expired") }
        ) else { return nil }
        let sent = try? await LinkDeadline.run(
            timeout: .seconds(10),
            operation: { () -> Bool in
                var clock: [[Double]] = []
                for _ in 0..<4 {
                    try await channel.send(TerminalPaintReport.clockProbe(t0: TerminalPaintReport.nowMs))
                    // A Mac without clock probes closes or ignores it: report without an offset.
                    guard let answer = try await channel.receive() else { break }
                    if let sample = TerminalPaintReport.clockSample(answer: answer, t3: TerminalPaintReport.nowMs) {
                        clock.append(sample)
                    }
                }
                let report = TerminalPaintReport(
                    program: program, samples: samples, clock: clock, rttMs: rtt,
                    agentCLIHybrid: DaemonTerminalSession.agentCLIHybridEnabled()
                )
                guard let line = report.line() else { return false }
                try await channel.send(line)
                return true
            },
            onCancel: { await channel.close(code: "eof", reason: "phone-frames expired") }
        )
        var summary: TerminalPaintSummary?
        if wantsSummary, sent == true {
            summary = try? await LinkDeadline.run(
                timeout: .seconds(2),
                operation: { try await channel.receive().flatMap(TerminalPaintSummary.init(answer:)) },
                onCancel: { await channel.close(code: "eof", reason: "paint summary expired") }
            )
        }
        await channel.close(code: "eof", reason: "")
        return summary
    }

    /// Whether the phone holds (or is opening) a link to the Mac.
    public func isLinked(macID: String) -> Bool {
        sessions[macID]?.link.target != nil
    }

    /// The Macs with a link now.
    public var linkedMacIDs: [String] {
        sessions.values.filter { $0.link.target != nil }.map(\.macID)
    }

    /// Pull to refresh on the Workspaces list: every linked Mac lists again.
    public func refreshWorkspaces() async {
        for session in sessions.values where session.workspaces.daemon != nil {
            await session.workspaces.refresh()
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

    /// A call (a Chief call, voice mode) runs on `macID`'s link, or none (nil):
    /// that link never parks while the call runs, and a parked one resumes
    /// now (PROTOCOL.md "Parked link"). Its replies, read aloud, would
    /// otherwise wait on the Mac until the phone comes back to the screen.
    public func setCallMac(_ macID: String?) {
        guard macID != callMacID else { return }
        callMacID = macID
        holdCallLink()
    }

    /// Moves the call's hold onto its Mac's current link.
    func holdCallLink() {
        let link = callMacID.flatMap { sessions[$0]?.link }
        guard callHold?.link != link.map(ObjectIdentifier.init) else { return }
        callHold?.hold.release()
        callHold = link.map { (ObjectIdentifier($0), $0.holdAwake()) }
    }

    /// Runs `body` with `macID`'s link held out of the park: a notification
    /// action in the background (Deny, a reply) resumes a parked link for its
    /// request, and the link parks again when it is done.
    func withLinkAwake<T>(_ macID: String, _ body: () async throws -> T) async rethrows -> T {
        let hold = sessions[macID]?.link.holdAwake()
        defer { hold?.release() }
        return try await body()
    }

    /// A surface of the Mac opened on screen (a terminal or browser tab): its link
    /// opens as for `touch`, and dials now even when presence, a cached list or an
    /// earlier failure says the Mac is offline. Offline is shown only after this
    /// dial fails (Leo, 2026-11-21: "we need to be able to do that ... just
    /// connect the f***ing s*** from iOS to Mac").
    public func openSurface(macID: String) {
        touch(macID)
        sessions[macID]?.link.send(.open)
    }

    /// Whether the Mac's tree lists the tab (it would get a live session now).
    public func hasLiveSession(tabID: String, macID: String?) -> Bool {
        session(tabID: tabID, macID: macID)?.tree?.surfaces[tabID] != nil
    }

    /// The Mac's screen of a terminal tab as plain text (`read-screen`, one
    /// short-lived `daemon` channel), for the grid card of a tab not opened
    /// in this launch (D5). Nil without a link or on any failure.
    public func terminalScreenText(tabID: String, macID: String? = nil) async -> String? {
        guard let owner = session(tabID: tabID, macID: macID), let surface = owner.tree?.surfaces[tabID],
              let link = owner.servedLink,
              let channel = try? await link.openChannel(service: "daemon", args: [:]) else { return nil }
        let client = DaemonClient(channel: channel)
        await client.start()
        defer { Task { await client.close() } }
        guard let reply = try? await client.request("read-screen", params: ["surface": surface]),
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              object["ok"] as? Bool != false,
              let data = object["data"] as? [String: Any] else { return nil }
        return data["text"] as? String
    }

    /// Files and Links previews for a terminal tab: real files on its Mac over
    /// the `file` service, relative paths resolved against the tab's directory.
    public func terminalArtifactSource(tabID: String, macID: String? = nil) -> any ArtifactSource {
        let owner = session(tabID: tabID, macID: macID)
        let directory = owner?.tree?.directories[tabID]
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
    public func terminalUploader(tabID: String, macID: String? = nil) -> @MainActor (LinkUpload.Payload, String) async throws -> String {
        let cwd = LinkUpload.folder(session(tabID: tabID, macID: macID)?.tree?.directories[tabID])
        return { [weak self] payload, name in
            guard let self, let owner = self.session(tabID: tabID, macID: macID), let link = owner.servedLink else {
                throw LinkUpload.Failure(code: "offline", message: "the Mac isn't connected")
            }
            do {
                return try await LinkUpload.upload(payload, name: name, cwd: cwd, over: link)
            } catch let failure as LinkUpload.Failure where cwd != nil && (failure.code == "forbidden" || failure.code == "not_found") {
                return try await LinkUpload.upload(payload, name: name, cwd: nil, over: link)
            }
        }
    }

    /// Where a terminal tab's attachments go in the upload queue: its Mac
    /// and folder (the engine falls back to the Mac's uploads folder when the
    /// folder is refused). Nil while the tab has no session on a Mac.
    public func terminalAttachmentDestination(tabID: String, macID: String? = nil) -> AttachmentDestination? {
        guard let owner = session(tabID: tabID, macID: macID) else { return nil }
        return AttachmentDestination(macID: owner.macID, cwd: owner.tree?.directories[tabID])
    }

    /// The normalized working directory captured by a terminal upload closure.
    public func terminalDirectory(tabID: String, macID: String? = nil) -> String? {
        LinkUpload.folder(session(tabID: tabID, macID: macID)?.tree?.directories[tabID])
    }

    // MARK: Chief

    /// Chief runs on the focused Mac's link: when the focus moves to a Mac
    /// whose link is served, Chief moves with it.
    func chiefFollowsFocus() {
        guard chiefMacID != focusedMacID else { return }
        let owner = focused
        guard let link = owner.servedLink else {
            if chiefMacID != nil {
                chiefOffline()
            } else {
                // Name the Mac first: what is written to its cloud copy is for this Mac
                // (the session's Chief target), not for whichever Mac connects next.
                ChiefSession.shared.macID = owner.macID
                useChiefCloudCopy(macName: owner.name)
            }
            return
        }
        Task { [weak self] in
            // Its pairing passes first (a refused link serves nothing).
            if let gate = owner.pairingGate, gate.link === link, !(await gate.passed.value) { return }
            guard let self, self.focused === owner, owner.servedLink === link else { return }
            await self.startChief(link)
        }
    }

    func chiefOffline() {
        chiefMacID = nil
        chiefLink = nil
        guard chiefLive else { return }
        // Live mode never falls back to the mock Chief.
        ChiefSession.shared.use(ChiefOfflineBackend())
        ChiefSession.shared.status = nil
        chiefLive = false
        useChiefCloudCopy(macName: ChiefSession.shared.macName)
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
            // The bar's words come from the Mac's shared presence (``ChiefSession/macPresence``):
            // "offline" only while the link is not up, never a copy set here.
            session.macPresenceSource = { [weak self] id in self?.store.macPresence(id) ?? .untracked }
            session.use(replica)
        }
    }

    /// Chief on the Mac: its Chief owner over the link's scoped `chief`
    /// channel (cmux-mobile-host). Every failure leaves Chief offline with the
    /// reason; there is no stand-in Chief.
    private func startChief(_ link: any MacLink) async {
        // One Chief per link: focus and serving can both ask for it.
        guard chiefLink != ObjectIdentifier(link as AnyObject) else { return }
        chiefLink = ObjectIdentifier(link as AnyObject)
        let session = ChiefSession.shared
        let owner = focused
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
        session.macPresenceSource = { [weak self] id in self?.store.macPresence(id) ?? .untracked }
        // A file a Chief message links to previews from this Mac (absolute paths only).
        let fileScope = ArtifactThumbnailOwner.remote(accountID: userID, macID: owner.macID, resource: "chief")
        session.fileSource = LinkFileArtifactSource(macName: owner.name, baseDirectory: nil,
                                                    thumbnailCacheScope: fileScope) { [weak owner] in
            await owner?.servedLink
        }
        // Chief's settings show this Mac's last known model until it answers.
        session.macID = owner.macID
        // A newer link (or another focused Mac) took over while this one was opening: leave it be.
        func current() -> Bool { focused === owner && (owner.currentLink as AnyObject?) === (link as AnyObject) }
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
            let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
            let client = DaemonClient(channel: channel)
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
            let hasChief = conversations.contains { summary in
                let ids = (summary["participants"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                return ids.contains(identity.chiefID) && ids.contains(identity.meID)
            }
            guard hasChief else {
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
            session.use(ChiefDaemonBackend(client: client))
            chiefLive = true
            chiefStatus = nil
        } catch {
            // An older hostd without the `chief` service closes it as unknown.
            let reason = LinkController.reason(error)
            log.info("chief channel refused: \(reason, privacy: .public)")
            offline(Self.chiefRefusal(reason, macName: owner.name))
        }
    }

    /// Try Again on Chief's unavailable bar: the Chief channel again, on the
    /// focused Mac's link that is up now. Without one, the bar says so.
    func retryChief() {
        // One open at a time: the one running now ends the try.
        guard !chiefStarting else { return }
        guard let link = focused.servedLink else {
            ChiefSession.shared.status = String(localized: "Your Mac isn't connected. Chief comes back when it is.")
            return
        }
        // Try Again opens it again, on the same link too.
        chiefLink = nil
        Task { [weak self] in await self?.startChief(link) }
    }

    /// The bar's sentence for a refused `chief` channel. hostd's own text
    /// ("cmux-tui session chief: No such file or directory") is for the log.
    static func chiefRefusal(_ reason: String, macName: String?) -> String {
        let mac = macName ?? String(localized: "your Mac")
        if reason.contains("unknown_service") || reason.contains("no service chief") {
            return String(localized: "This Mac's cmux is too old for Chief on iPhone. Update cmux on the Mac.")
        }
        // hostd closes the channel when the owner's socket is missing ("daemon channel closed").
        if reason.contains("No such file") || reason.contains("not set up") || reason.contains("Connection refused")
            || reason.contains("channel closed") {
            // retry-prompt-ok: a step on the Mac (open cmux) the phone is not told about; the bar's
            // Try Again (retryChief) reopens the channel once the person has done it.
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

    /// The Mac sent its workspaces: a "didn't send its workspaces" left by the deadline on a slow
    /// first load no longer stands, so Diagnostics drops it with no Retry (Leo, 2026-11-27: "An error
    /// set by a timeout clears when the next good data arrives").
    func workspacesArrived(_ session: MacSession) {
        guard session.daemonError != nil else { return }
        session.daemonError = nil
        updateDiagnostics(session)
    }

    private func apply(_ tree: DaemonTree, session: MacSession) {
        let macID = session.macID
        guard sessions[macID] === session else { return }
        session.tree = tree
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
            chatSessionChanged(id: used.tabID, macID: used.macID)
        }
        store.replaceWorkspaces(macID: macID, with: tree.workspaces)
        store.handleMacData(.received(count: tree.workspaces.count), macID: macID)
        workspacesArrived(session)
        // Rows of tabs and workspaces closed on the Mac or on this phone leave the Feed.
        feedStore.setOpenTabs(FeedOpenTabs(tree: tree), macID: macID)
        session.fedData = true
        // Streamed browser tabs of workspaces closed on the Mac go: a redial
        // must not open them again (transport-verify-20261019.md defect 7).
        // This phone's pending workspaces keep theirs.
        let liveTabs = sessions.values.reduce(into: Set<String>()) { tabs, other in tabs.formUnion(other.tree?.surfaces.keys ?? [:].keys) }
        StreamedBrowserDirectory.shared.retain(tabs: liveTabs.union(store.workspaces.flatMap { $0.tabs.map(\.id) }))
        // New browser tabs of this Mac open on the phone or stream, as the person's rule says.
        StreamedBrowserDirectory.shared.listed(macID: macID, browserTabs: tree.workspaces.flatMap { workspace in
            workspace.tabs.filter { $0.kind == .browser }.map { (id: $0.id, url: $0.url) }
        })
        ConnectTimeline.shared.mark("workspaces_live", detail: "\(tree.workspaces.count) workspaces")
        scheduleSnapshotSave()
        // History items name their workspace and tab once the tree places their session.
        if session.acpmux.isReady { session.feed.hydrate(Array(session.acpmux.sessions.values)) }
        session.terminalFeed.treeChanged(tree, macID: macID, connection: session.workspaces.connectionSerial)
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
            store.macFailure[macID] = .authRequired
        case .connecting:
            if store.macData[macID]?.source == .live { store.handleMacData(.disconnected(at: Date()), macID: macID) }
            store.handleMacData(.connecting, macID: macID)
            if store.macConnection[macID] == nil || store.macConnection[macID] == .connected {
                store.macConnection[macID] = .connecting
            }
        case .connected:
            // Written only when it changes: each write re-runs everything that reads it.
            if store.macConnection[macID] != .connected { store.macConnection[macID] = .connected }
            // The Mac answered: a dial failure from before no longer stands (a daemon that
            // did not answer is cleared once its workspaces come).
            if let failure = store.macFailure[macID], failure != .serviceDown { store.macFailure[macID] = nil }
        case .waiting(_, _, let reason, _):
            store.handleMacData(.failed("Offline"), macID: macID)
            store.macConnection[macID] = .failed("Offline")
            // The dial reached no Mac, or the Mac refused: which, for the Mac's view (cmux#52200).
            let failure = Self.failure(waitingReason: reason)
            if store.macFailure[macID] != failure { store.macFailure[macID] = failure }
        }
        scheduleSnapshotSave()
    }

    /// A Mac's terminal tabs say it is offline once its link has been down
    /// for a bounded time, or at once when presence says so (T-LIFE-13:
    /// offline label ≤ 5 s), never "Reattaching…" for 20 minutes (D4).
    func updateTerminalsOffline(_ session: MacSession) {
        let phase = session.link.phase
        let down = session.outage.follow(phase, at: instants.now())
        updateMacStalled(session, down: down)
        // A closed (idle) link cannot reattach: its terminals say so until it opens again.
        // Not while the team is still starting (a cold launch before its first list):
        // nothing has dialed yet, so nothing has failed.
        // The link's own phase is the source ``AppStore/macPresence(_:)`` is built from, so it is
        // read here directly: a presence read can trail the phase and hold the tabs "online"
        // through a drop, which leaves them unattached when the link returns.
        let offline = LinkOutageClock.terminalsOffline(phase, down: down, teamStarted: registeredTeamID != nil)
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

    /// The app is in front again with `session`'s link down: its outage counts from `now`
    /// (``LinkOutageClock/foregrounded(at:)``), and what the old count put up while the app was
    /// away comes down: terminals offline (Send refused, "Mac offline") and the stall's "Not
    /// responding" show again only once the outage, from now, lasts its bound; the banner is set
    /// again from the link's phase.
    func outageRestarted(_ session: MacSession, at now: ContinuousClock.Instant) {
        session.outage.foregrounded(at: now)
        let macID = session.macID
        if store.macConnection[macID] == .failed(Self.stalledLine) {
            store.macConnection[macID] = .connecting
            if store.macFailure[macID] == .hostUnreachable { store.macFailure[macID] = nil }
        }
        if session === focused { banner = nil }
        phaseChanged(session)
    }

    /// Why a dial failed, from the link's display reason (``LinkController/reason(_:)``), for
    /// ``AppStore/macFailure``.
    nonisolated static func failure(waitingReason reason: String) -> MacLinkFailure {
        switch reason {
        case LinkController.reason(LinkError(code: "not_admitted", message: "")): .notAllowed
        case LinkController.reason(LinkError(code: LinkError.unauthorized, message: "")): .authRequired
        case LinkController.reason(LinkError(code: LinkError.tailscaleOffPhone, message: "")): .tailscale(.phoneOff)
        case LinkController.reason(LinkError(code: LinkError.tailscaleOffMac, message: "")): .tailscale(.macOff)
        case LinkController.reason(LinkError(code: LinkError.tailscaleUnreachable, message: "")): .tailscale(.unreachable)
        case LinkController.reason(LinkError(code: LinkError.tailscaleNoAnswer, message: "")): .tailscale(.noAnswer)
        case LinkController.reason(LinkError(code: LinkError.tailscaleUnsupported, message: "")): .tailscale(.unsupported)
        default: .hostUnreachable
        }
    }

    /// The stall's line (``updateMacStalled(_:down:)``).
    static let stalledLine = "Not responding"

    /// How long a redial may run before the Mac's view says it didn't answer: the shared quiet
    /// bound, twice that for a first dial (a slow connect is not a dead Mac).
    static let macStallAfter: Duration = QuietStatusGate.threshold

    /// A Mac whose link stays down while the phone keeps redialing it (frozen, overloaded, or a
    /// socket the service still holds open, so it lists the Mac online): past ``macStallAfter`` its
    /// view says the Mac didn't answer (``MacReachability/noAnswer``) with Retry, instead of the service's "Online" for as long
    /// as the redials last (cmux#52200 walk: a frozen Mac read "Online" for 5 minutes). A connected
    /// link clears it (`updateMacState`).
    private func updateMacStalled(_ session: MacSession, down: Duration) {
        session.stallTask?.cancel()
        session.stallTask = nil
        let macID = session.macID
        guard case .connecting(_, let attempt) = session.link.phase, session.linkDownSince != nil else { return }
        let bound = attempt <= 1 ? Self.macStallAfter * 2 : Self.macStallAfter
        guard down < bound else {
            if store.macConnection[macID] == .connecting { store.macConnection[macID] = .failed(Self.stalledLine) }
            if store.macFailure[macID] == nil { store.macFailure[macID] = .hostUnreachable }
            return
        }
        let wait = bound - down
        session.stallTask = Task { [weak self, weak session] in
            guard let clock = self?.clock else { return }
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self, let session, self.sessions[session.macID] === session else { return }
            self.updateTerminalsOffline(session)
        }
    }

    /// One line per linked Mac for its section header and Settings.
    private func statusLines() -> [String: String] {
        var status: [String: String] = [:]
        for session in sessions.values {
            guard let target = session.link.target,
                  let line = session.link.phase.statusLine(macName: target.name, media: session.link.media,
                                                           block: session.link.networkBlock) else { continue }
            // Keep the section header actionable and calm. Raw acpmux/daemon
            // failures belong in diagnostics, never in the normal status line.
            status[target.macID] = session.outdated ? "\(line) · Update cmux on this Mac" : line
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
        updateDiagnostics(session)
        updateMacState(session)
        workspacesLinkBack(session)
        updateTerminalsOffline(session)
        updateNetworkReturnWatch()
        let status = statusLines()
        if status != store.macLinkStatus { store.macLinkStatus = status }
        // The banner speaks for the focused Mac only: another Mac's link
        // shows in its own section header.
        guard session === focused else { return }
        let phase = session.link.phase
        bannerTask?.cancel()
        let name = session.link.target?.name ?? "Mac"
        switch phase {
        case .idle:
            banner = nil
        case .macOffline:
            banner = .macOffline(name, identity: session.macID)
        case .signedOut:
            banner = .signedOut
        case .connected:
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
        case .connecting(_, let attempt):
            if attempt == 1, !everConnected {
                banner = .connecting(to: name, identity: session.macID)
            } else {
                banner = .reconnecting(to: name, identity: session.macID)
            }
        case .waiting(let transport, let attempt, let reason, _):
            banner = Self.waitingBanner(
                macName: name, transport: transport, reason: reason, attempt: attempt,
                wasConnected: session.link.target.map { connectedMacIDs.contains($0.macID) } ?? false,
                relayAvailable: relayAvailable, identity: session.macID)
        }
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
                                          relayAvailable _: Bool?, identity: String? = nil) -> ConnectionBannerState {
        if reason == LinkController.reason(LinkError(code: "offline", message: "")) {
            return .macOffline(macName, identity: identity)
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
