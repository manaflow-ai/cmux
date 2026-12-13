import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextTabs
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// Opening agent chat tabs on the workspace store with zero wait, and letting their view state
/// go when the store drops them (cmux-tui/spec/commands.md, new-conversation-tab).
extension AgentTabStore {
    /// The `origin` of the app's `new-conversation-tab` requests for agent chats.
    static let createOrigin = "cmux-next-agent-tab"

    /// Adds a new agent chat tab to `pane`'s strip. The tab shows at once (R81): a create intent on the store's
    /// log shows a provisional tab until the store's tab replaces it; a refusal removes it again. View state
    /// (seed, new tab page, spare page, link) is kept under the provisional id and moves to the store's id then.
    ///
    /// - Parameters:
    ///   - pane: The pane (its daemon handle).
    ///   - daemon: The daemon that owns the pane.
    ///   - session: The acpmux session it shows; nil starts a new chat.
    ///   - seed: What a new chat inherits (cwd, a draft); ignored with a session.
    ///   - newTab: Shows the new tab page until it becomes a chat; the handler gets the terminal or browser choices and shortcut edits.
    ///   - spare: A prewarmed page (``makeSpare(_:)``) the new tab page adopts.
    ///   - linked: A `cmux://session/<id>` link opened it: its page refuses a session the daemon does not have instead of falling back.
    ///   - adopt: The outside chat it resumes (`harness:agentSessionId`).
    ///   - idempotencyKey: The creation's key; a retry with it returns the same tab. Fresh by default.
    ///   - split: The tab opens in a new pane on that side of `pane` (`conversation-tab-split-v1`): one daemon
    ///     commit, shown at once in a provisional pane, never in `pane`'s strip.
    ///   - revealTurn: The selection the page opens with, including a subagent within the session.
    /// - Throws: ``AgentTabRefusal`` when the pane cannot hold one (nothing is shown).
    func open(in pane: PaneID, of daemon: DaemonService, session: String? = nil, seed: AgentPaneSeedSource? = nil,
              newTab: (page: AgentPaneNewTab, handler: NewTabPageHandler)? = nil, spare: AgentPaneView? = nil,
              linked: Bool = false, adopt: AgentPaneAdopt? = nil, host: String? = nil,
              idempotencyKey: String = UUID().uuidString.lowercased(), split: SplitDirection? = nil, around: CmuxNextDaemon.SplitID? = nil, sizing: SplitSizingPolicy? = nil,
              after previousCreate: ActionWork? = nil, revealTurn: String? = nil, place: RemoteChatPlace = .here) throws -> AgentTabPending {
        guard let localHost, holdsTabs(daemon), reachable(daemon) else {
            if let spare, recycle?(spare) != true { retirer.retire(spare) }
            let reason = !reachable(daemon) ? RefusalStrings.agentTabsDisconnected
                : localHost == nil ? RefusalStrings.agentTabCreateFailed : RefusalStrings.agentTabsUnsupported
            throw AgentTabRefusal(message: reason)
        }
        let record: AgentSessionRef
        if let refusal = Self.hostRefusal(host, localHost: localHost, chiefHost: chiefHost, daemonIsLocal: daemon.isLocal) {
            if let spare, recycle?(spare) != true { retirer.retire(spare) }
            throw AgentTabRefusal(message: refusal)
        }
        // A chat a chat of that machine started there (its daemon listed it, `agent-session-children`):
        // that machine's own chat, filed under its store, which checks it against its own list. Its
        // lineage is read under that store's `registry:<id>` (the wire notes it there too); with no
        // store id yet the tab could not be filed under it either, so the open is refused below.
        let remoteHost = !daemon.isLocal ? Self.registryHost(of: daemon) : nil
        let remoteChild = !daemon.isLocal && host == nil && adopt == nil
            && session.map { id in
                guard let remoteHost else { return false }
                return RemoteAgentSessionLinks.shared.parent(of: id, host: remoteHost) != nil
            } == true
        // A session never leaves its machine (cx-k21v): a pane of another machine never gets a
        // chat of this Mac (its session, an outside chat it resumes, a past chat of this Mac's list;
        // the New Tab page's open-here included). The store binds a `registry:` tab's session only
        // through that machine's agent-session-start (cmux-tui conversation_tabs_wire.rs).
        if !daemon.isLocal, !remoteChild, session != nil || adopt != nil || seed?.namesLocalChat == true {
            if let spare, recycle?(spare) != true { retirer.retire(spare) }
            throw AgentTabRefusal(message: RefusalStrings.agentTabMachineMismatch)
        }
        // A new chat in a pane of another machine runs on that machine: the tab records that machine's store as its host and its
        // session daemon starts the chat there (``startRemoteChat``), never this Mac's acpmux (cx-k21v); this Mac's chats were refused above.
        let remote = (!daemon.isLocal || place.machine != nil) && host == nil // `place`: a chat of another computer here (D3)
        var seed = seed, spare = spare
        if remote {
            guard let registry = Self.registryHost(of: place.machine ?? daemon) else {
                if let spare, recycle?(spare) != true { retirer.retire(spare) }
                throw AgentTabRefusal(message: RefusalStrings.agentTabsDisconnected)
            }
            // The same New Tab page shows (its terminal and browser choices act in this pane); its
            // chat starts on that machine at the first send (``RemoteAcpmuxWire``). A prewarmed
            // spare is connected to this Mac's acpmux, so it is never adopted here.
            if let spare, recycle?(spare) != true { retirer.retire(spare) }
            seed = remoteChild ? nil : (seed ?? AgentPaneSeedSource(AgentPaneSeed(cwd: place.folder ?? newTab?.page.cwd)))
            spare = nil
            record = AgentSessionRef(host: registry, hostName: remoteMachineName(place.machine ?? daemon), session: remoteChild ? session : nil, harness: nil)
            if place.machine != nil { seed?.startsIn(place.folder) }
        } else {
            record = AgentSessionRef(host: host ?? localHost, hostName: localHostName, session: session, harness: adopt?.harness)
        }
        let provisional = ProvisionalTab()
        let key = provisional.id, snapshot = provisional.conversation(ConversationTabRef(agentSession: record))
        let atomicSizing = LayoutSizingCoordinator.agentSplitSizing(split: split, around: around, sizing: sizing, daemon: daemon)
        let splitPane = split.map { ($0, ProvisionalPane(holding: snapshot).wrapping(around).sized(atomicSizing)) } // `around`: Insert New at a divider wraps that split
        let sendsSplitID = daemon.supports(DaemonCapability.splitClientSplitID.rawValue)
        let store = daemon.store
        let scoped = AgentTabKey(machine: daemon.machineID, key: key)
        store.onTabCreated = { [weak self, machine = daemon.machineID] provisional, tab in
            self?.tabCreated(provisional, as: AgentTabCreated(key: tab.id, surface: tab.surface), machine: machine)
        }
        let transaction = ClientTransactionID.generate()
        // Publishing the provisional tab can immediately initialize its page, including a prewarmed spare.
        if let revealTurn { pendingTurns[scoped] = revealTurn; SubagentTabTitles.shared.bind(reveal: revealTurn, of: session, toTab: key) }
        store.intend(splitPane.map { Intent.splitPane(pane: pane, direction: $0.0, ratio: 0.5, provisional: $0.1) } ?? .createTab(pane: pane, provisional: snapshot),
                     transaction: transaction)
        if let session { sessions[scoped] = session }
        newTabPages[scoped] = newTab
        if session == nil { seeds[scoped] = seed }
        if linked { linkedSessions.insert(scoped) }
        if let adopt { adoptions["\(adopt.harness):\(adopt.agentSessionId)"] = scoped.relaunchKeyCandidates[0] } // the tab and its machine
        track(key, in: store, machine: daemon.machineID); openedInPane[scoped] = pane // its workspace's folders before a pane lists it
        if let spare, let newTab { adoptSpare(spare, key: scoped, page: newTab.page) }
        let pending = AgentTabPending(key: key, surface: snapshot.surface)
        if remote { remoteCreations[scoped] = pending }
        pending.result = Task { [weak self, pending] () throws -> AgentTabCreated in
            var sentCreate = false; do {
                _ = await previousCreate?.value; guard let self, !store.creations.wasCancelled(transaction) else { throw CancellationError() }
                sentCreate = true; let (created, sequence) = try await createChat(place, pane, daemon, record, idempotencyKey, transaction,
                                                           splitPane.map { ConversationTabSplit(direction: $0.0, paneID: $0.1.paneID, splitID: sendsSplitID ? $0.1.splitID : nil, around: around, sizing: atomicSizing) })
                // Closed first (CancelledCreation): nothing moves to the store's tab, which the store
                // hides and closes; the page's view state goes.
                if !store.creations.wasCancelled(transaction) { tabCreated(key, as: created, machine: daemon.machineID) }
                // The store's tab replaces the provisional one in one step, never beside it.
                ProvisionalTab.created(transaction, surface: created.surface, in: store)
                if let sequence { store.noteSettled(transaction, at: sequence) } else { store.noteSettledAtNextSnapshot(transaction) }
                if split != nil { await store.applied(transaction, connection: daemon.connection) }
                if store.creations.wasCancelled(transaction) { throw CancellationError() }
                // A chat its page started (or the harness acpmux reported) before the store answered binds now.
                if let started = sessions[AgentTabKey(machine: daemon.machineID, key: created.key)], !remote {
                    sendSession(started, for: created.key, machine: daemon.machineID)
                }
                return created
            } catch {
                // Only keep a cancelled intent in the log if `create` was actually sent; if cancelled before sending, reject immediately.
                if !sentCreate || !(error is CancellationError) || !store.creations.wasCancelled(transaction) { store.rejectIntent(transaction) }
                self?.release(key, machine: daemon.machineID)
                throw error
            }
        }
        return pending
    }

    /// Why a tab cannot open on the session host `host`, nil when it can: none, this Mac's own
    /// host, or this app's Chief home (`chief:<home id>`, a Chief subagent's tab), or in a pane of
    /// this Mac any other Chief home's, which is this Mac's too (#25262). Another
    /// machine's session never opens in a tab of this Mac (cx-k21v), and the refusal says so
    /// (`app_agent_open` with `host: "cmux16"` said only "see the app log", 2026-10-20). This
    /// Mac's host never opens in a pane of another machine (`daemonIsLocal` false) either.
    static func hostRefusal(_ host: String?, localHost: String?, chiefHost: String?, daemonIsLocal: Bool) -> String? {
        guard let host, host != chiefHost, !(daemonIsLocal && host.hasPrefix(ChiefHomeAcpmux.hostPrefix)) else { return nil }
        if host == localHost { return daemonIsLocal ? nil : RefusalStrings.agentTabMachineMismatch }
        return RefusalStrings.agentTabRunsOnHost(host)
    }

    /// ``open(in:of:session:seed:newTab:spare:linked:adopt:idempotencyKey:)`` in `pane`: the tab
    /// shows and is selected now (unless `select` is false); the store's tab keeps the selection
    /// when it replaces it, then `then` gets its id. A refusal is reported through the registry.
    /// Returns false when the pane cannot hold an agent tab.
    /// `hidden`: the tab never shows in `pane`'s strip (a chat bound for a new chat dock). `host`: the session's host (nil: this Mac's).
    @discardableResult
    func openTab(in pane: PaneController, session: String? = nil, host: String? = nil, seed: AgentPaneSeedSource? = nil,
                 newTab: (page: AgentPaneNewTab, handler: NewTabPageHandler)? = nil, spare: AgentPaneView? = nil,
                 linked: Bool = false, select: Bool = true, hidden: Bool = false, split: SplitDirection? = nil, around: CmuxNextDaemon.SplitID? = nil, sizing: SplitSizingPolicy? = nil, focuses: Bool = true,
                 place: RemoteChatPlace? = nil, then: (@MainActor (String) -> Void)? = nil, failed: (@MainActor () -> Void)? = nil) -> Bool {
        let daemon = pane.daemon, previous = split == nil ? nil : pane.workspace?.pendingCreate, asks = session == nil && host == nil && newTab == nil
        let pending: AgentTabPending
        do {
            pending = try open(in: pane.pane.handle, of: daemon, session: session, seed: seed, newTab: newTab, spare: spare, linked: linked, host: host, split: split, around: around, sizing: sizing, after: previous,
                               place: place ?? (asks ? pane.services.remoteTerminals.chatPlace(besides: pane.selectedTab, home: daemon) : .here))
        } catch {
            pane.services.registry.refuse((error as? AgentTabRefusal)?.message ?? RefusalStrings.agentTabCreateFailed)
            return false
        }
        // A split's tab takes focus in its provisional pane now, then in the store's (as a terminal split does),
        // unless the caller keeps focus where it is (`focuses` false: a tab dropped on its own pane's edge).
        let content = split == nil || !focuses ? nil : pane.workspace, intent = content?.beginFocusIntent()
        content?.focus.expect(.tab(pending.key), generation: intent)
        // The selection follows the provisional tab to the created one (`moveSelection`).
        if select { pane.selectWhenReported(surface: pending.surface) }
        if hidden {
            pane.pendingDock.opened(pending.key)
            pane.apply(pane.snapshot())
        }
        let work: ActionWork = Task {
            do {
                let created = try await pending.value()
                content?.expectFocus(on: created.surface, generation: intent)
                if hidden { pane.pendingDock.created(pending.key, as: created.key) }
                if select, !hidden, !daemon.isLocal, pane.stripModel.selectedID?.rawValue != created.key { pane.selectWhenReported(surface: created.surface) }
                then?(created.key); return nil
            } catch {
                if hidden { pane.dockFinished(pending.key) }
                failed?()
                guard !(error is CancellationError) else { return nil }
                daemon.logger.error("new-conversation-tab (agent) failed: \(String(describing: error), privacy: .public)")
                return "\(RefusalStrings.agentTabCreateFailed)"
            }
        }
        if split != nil { pane.workspace?.pendingCreate = work }
        pane.services.registry.track(work)
        return true
    }

    /// The store created provisional tab `key` as `created` (its reply, or the echo on the event
    /// that added it, whichever came first): view state and the selection move to it.
    func tabCreated(_ key: String, as created: AgentTabCreated, machine: String? = nil) {
        rekey(key, to: created.key, machine: machine)
        moveSelection(key, created.surface)
    }

    /// The store answered the creation: view state under provisional `key` moves to `real`, and `key` keeps resolving to it until the provisional tab is gone.
    func rekey(_ key: String, to real: String, machine: String? = nil) {
        guard key != real else { return }
        let scoped = tabKey(key, machine: machine)
        let realKey = AgentTabKey(machine: scoped.machine, key: real)
        aliases[scoped] = real
        OutboundTab.rekeyed(key, to: real); SubagentTabTitles.shared.rekey(key, to: real) // keep outbound + subagent identity on the daemon tab
        if remoteCreations[scoped] != nil || remoteSeeds[scoped] != nil { remoteAliases[scoped] = real }
        if let view = views.removeValue(forKey: scoped) {
            // A page made under the store's id meanwhile (another window) gives way to the one shown.
            if let other = views[realKey], other !== view { retirer.retire(other) }
            views[realKey] = view
        }
        if let value = sessions.removeValue(forKey: scoped) { sessions[realKey] = value }
        unsentDrafts.move(key, to: real, machine: scoped.machine); newTabOmnibars.rekey(from: scoped, to: realKey, oldTabKey: scoped.key, newTabKey: realKey.key, row: views[realKey]?.topBar.view as? NewTabOmnibarRow)
        if let value = newTabPages.removeValue(forKey: scoped) { newTabPages[realKey] = value }
        if let value = seeds.removeValue(forKey: scoped) { seeds[realKey] = value }
        if let value = remoteSeeds.removeValue(forKey: scoped) { remoteSeeds[realKey] = value }
        if let value = remoteCreations.removeValue(forKey: scoped) { remoteCreations[realKey] = value }
        if let value = remoteStarts.removeValue(forKey: scoped) { remoteStarts[realKey] = value }
        let movedTurn = pendingTurns.removeValue(forKey: scoped); if let movedTurn, views[realKey] == nil { pendingTurns[realKey] = movedTurn }
        if let value = wakeStates.removeValue(forKey: scoped) { wakeStates[realKey] = value }
        if linkedSessions.remove(scoped) != nil { linkedSessions.insert(realKey) }; if let origin = cloudPageOrigins.removeValue(forKey: scoped.key) { cloudPageOrigins[realKey.key] = origin }
        adoptions = adoptions.mapValues { $0 == scoped.relaunchKeyCandidates[0] ? realKey.relaunchKeyCandidates[0] : $0 }
        if let store = tabStores.removeValue(forKey: scoped) { tabStores[realKey] = store }; if let value = openedInPane.removeValue(forKey: scoped) { openedInPane[realKey] = value }
        if checkpointFocusTab == key { checkpointFocusTab = real }
        // The provisional alias goes once the tree settles: live callbacks then name the store tab (conversion, project reads).
        if let view = views[realKey] { wire(view.model, key: real, machine: scoped.machine); followBound(realKey); if let movedTurn { view.revealTurn(movedTurn) } }
        seenLive.remove(scoped)
    }

    /// Local tab `key` adopts the prewarmed `spare` as its page; the chat it becomes still opens tabs (cx-ckt2z).
    func adoptSpare(_ spare: AgentPaneView, key: String, page: AgentPaneNewTab) { adoptSpare(spare, key: tabKey(key), page: page) }

    func adoptSpare(_ spare: AgentPaneView, key: AgentTabKey, page: AgentPaneNewTab) {
        standaloneViews.remove(spare)
        (views[key], spare.model.allowsTabConversion) = (spare, true)
        wire(spare.model, key: key.key, machine: key.machine)
        spare.adoptNewTab(page) // the tab's New Tab context only: it adopts no chat (ask-acaf57cddd); a chat opens by its own bind (track's followBound)
    }

    /// Local tab `key`, which shows this Mac's chat `session`, adopts the prewarmed, connected `spare`:
    /// the page switches to the chat in place (``AgentPaneView/adoptSession(_:revealTurn:moved:)``).
    /// A spare that refuses (no longer an untouched New Tab page) goes back to the pool or is retired,
    /// and the tab gets nothing from it. A released chat's kept place rides on the adopt event, then is dropped. `session` nil: a new chat adopts it with `seed`, which the page gets after its handshake (``AgentPaneSeedAdopter``).
    @discardableResult
    func adoptSpare(_ spare: AgentPaneView, key: String, session: String, revealTurn: String?) -> Bool { adoptSpare(spare, key: tabKey(key), session: session, revealTurn: revealTurn) }

    func adoptSpare(_ spare: AgentPaneView, key: AgentTabKey, session: String?, revealTurn: String?, seed: AgentPaneSeedSource? = nil) -> Bool {
        let moved: @MainActor () -> Void = { [weak spare] in
            // A Chromium page's window follows its view only when told (CEFHostView.pagesNeedUpdate).
            guard let window = spare?.window else { return }
            NotificationCenter.default.post(name: Notification.Name.browserChildWindowPagesNeedUpdate, object: window, userInfo: [browserPagesForceUpdateKey: true])
        }
        guard session.map({ spare.adoptSession($0, tab: key.key, revealTurn: revealTurn, place: wakeStates[key]?.place, moved: moved) }) ?? seed.map({ AgentPaneSeedAdopter(spare).adopt($0, moved: moved) }) ?? false else {
            AgentPaneSpareOutcome.refused.trace(note: spare.model.spareRefusal, why: spare.model.spareRefusalReason, into: retirer.sources)
            if let revealTurn { pendingTurns[key] = revealTurn }
            if recycle?(spare) != true { retirer.retire(spare) }
            return false
        }
        AgentPaneSpareOutcome.adopted.trace(into: retirer.sources)
        standaloneViews.remove(spare)
        (views[key], spare.model.allowsTabConversion, wakeStates[key]) = (spare, true, nil)
        wire(spare.model, key: key.key, machine: key.machine)
        return true
    }

    /// The page of tab `key` reported `session` (a new chat started, or the user changed the chat
    /// in this tab): a compare-and-swap from the session the tab shows, as a store intent
    /// (`Intent.bindAgentSession`): the record shows the new session at once, and a refusal (a
    /// change another device made first) removes it again with a reason.
    func sendSession(_ session: String, for key: String, machine: String? = nil) {
        let scoped = tabKey(key, machine: machine)
        let key = scoped.key
        // Not created yet: the creation answer binds it (``open(in:of:session:seed:newTab:spare:linked:adopt:idempotencyKey:)``).
        // A chat of another machine: its daemon bound the session it started (cx-k21v).
        guard !ProvisionalTab.isProvisional(key), bindsHere(key, machine: scoped.machine) else { return }
        guard let record = record(for: scoped)?.record else {
            // The store answered but its tree does not list the tab yet: bind once it does.
            guard tabStores[scoped] != nil else { return }
            // task-owner: one wait for the tree to list a tab the store just created
            Task { [weak self] in
                for await listed in ObservationStream({ [weak self] in self?.record(for: scoped) != nil }) where listed {
                    self?.sendSession(session, for: key, machine: scoped.machine)
                    return
                }
            }
            return
        }
        // The record holds every pending bind: the next expects it. A new harness (acpmux's, cx-w4bbw) alone binds too.
        let (expected, harness) = (record.session, views[scoped]?.model.transport.sessions.harness(of: session))
        guard expected != session || (harness != nil && harness != record.harness), let store = self.record(for: scoped)?.store, let surface = store.tab(id: key)?.surface else { return }
        let transaction = ClientTransactionID.generate()
        store.intend(.bindAgentSession(surface: surface, session: session, harness: harness), transaction: transaction)
        // task-owner: one compare-and-swap; its answer settles or rejects the intent
        Task { [weak self] in
            let (outcome, sequence) = await self?.bindScoped(scoped, surface, expected, session, harness) ?? (.failed, nil)
            switch outcome {
            case .taken:
                if let sequence { store.noteSettled(transaction, at: sequence) } else { store.noteSettledAtNextSnapshot(transaction) }
            case .conflict:
                store.rejectIntent(transaction)
                if expected != session { self?.actionRegistry?.refuse(RefusalStrings.agentTabSessionConflict) } // a harness alone: silent
            case .failed:
                store.rejectIntent(transaction)
                if expected != session { self?.actionRegistry?.refuse(RefusalStrings.agentTabSessionNotSaved) }
            }
        }
    }

    /// Whether tab `key`'s session is bound from this app: not for a chat of another machine,
    /// whose daemon binds the session it starts (cx-k21v).
    func bindsHere(_ key: String, machine: String? = nil) -> Bool {
        let scoped = tabKey(key, machine: machine)
        return remoteSeeds[scoped] == nil && remoteCreations[scoped] == nil
            && record(for: scoped)?.record.host.hasPrefix(AgentTabRemoteStart.registryPrefix) != true
    }

    /// The tab already resuming the outside chat `adopt` while a tree lists it.
    func tab(resuming adopt: AgentPaneAdopt) -> String? {
        guard let stored = adoptions["\(adopt.harness):\(adopt.agentSessionId)"].map(AgentTabKey.init(relaunchStorageKey:)), case let key = stored.key,
              let (record, store) = self.record(for: stored.machine.isEmpty ? tabKey(key) : stored), isAgentTab(key, machine: stored.machine.isEmpty ? nil : stored.machine),
              case .connected = store.connectionState,
              record.host == localHost else { return nil }
        return key
    }

    /// The outside chat tab `key` resumes (``tab(resuming:)`` the other way round), if any.
    func adoption(of key: String) -> AgentPaneAdopt? {
        guard let entry = adoptions.first(where: { AgentTabKey(relaunchStorageKey: $0.value).key == key }),
              let colon = entry.key.firstIndex(of: ":") else { return nil }
        return AgentPaneAdopt(harness: String(entry.key[..<colon]), agentSessionId: String(entry.key[entry.key.index(after: colon)...]))
    }

    /// "This chat runs on <machine>" for tab `key`, whose session another Mac's acpmux runs.
    func notice(for key: String) -> AgentTabElsewhereView? {
        let scoped = tabKey(key)
        if let notice = notices[scoped] { return notice }
        guard let localHost, let (record, store) = record(for: scoped), record.host != localHost else { return nil }
        let notice = AgentTabElsewhereView(machine: record.hostName)
        notices[scoped] = notice
        track(scoped.key, in: store, machine: scoped.machine)
        return notice
    }

    func notice(for key: String, machine: String) -> AgentTabElsewhereView? {
        let scoped = resolvedKey(AgentTabKey(machine: machine, key: key))
        if let notice = notices[scoped] { return notice }
        guard let localHost, let (record, store) = record(for: scoped), record.host != localHost else { return nil }
        let notice = AgentTabElsewhereView(machine: record.hostName)
        notices[scoped] = notice
        track(scoped.key, in: store, machine: scoped.machine)
        return notice
    }

    /// A tab this client closed (``TabContentCache/release(_:)``). A tab the trees still list (the
    /// close failed, or its event has not arrived) keeps its page until its tree drops it.
    func releaseIfGone(_ key: String) {
        var candidates = Set<AgentTabKey>(); views.entries.filter { $0.key.key == key }.forEach { candidates.insert($0.key) }; tabStores.entries.filter { $0.key.key == key }.forEach { candidates.insert($0.key) }; sessions.entries.filter { $0.key.key == key }.forEach { candidates.insert($0.key) }; newTabPages.entries.filter { $0.key.key == key }.forEach { candidates.insert($0.key) }
        if candidates.isEmpty {
            if record(for: tabKey(key)) == nil { release(resolve(key)) }
        } else {
            for scoped in candidates where record(for: scoped) == nil { release(scoped.key, machine: scoped.machine) }
        }
    }

    /// Stops tab `key`'s page and forgets its view state.
    func release(_ key: String, machine: String? = nil) {
        let scoped = tabKey(key, machine: machine)
        let key = scoped.key
        if let view = views.removeValue(forKey: scoped) {
            // Its machine link is no longer pushed; the last page gone ends that observation.
            machineLink.forget(view)
            // An untouched new tab page goes back to the pool (no teardown, no rebuild, R81); a
            // page of another machine's chat never does (NewTabSparePool.recycle, cx-k21v).
            if newTabPages[scoped] != nil, recycle?(view) == true {
                standaloneViews.add(view)
            } else {
                retirer.retire(view, keeping: newTabPages[scoped] == nil && !view.model.remoteChat && !view.model.neverPooled ? view.model.sessionId : nil)
            }
        }
        notices[scoped] = nil
        sessions[scoped] = nil
        newTabPages[scoped] = nil
        seeds[scoped] = nil
        remoteSeeds[scoped] = nil
        remoteCreations[scoped] = nil
        remoteStarts.removeValue(forKey: scoped)?.cancel()
        adoptions = adoptions.filter { $0.value != scoped.relaunchKeyCandidates[0] }
        aliases.removeAliases(of: key, machine: scoped.machine)
        remoteAliases.removeAliases(of: key, machine: scoped.machine)
        linkedSessions.remove(tabKey(key, machine: machine))
        pendingTurns[scoped] = nil; SubagentTabTitles.shared.clear(key)
        wakeStates[scoped] = nil
        tabStores[scoped] = nil; openedInPane[scoped] = nil
        unsentDrafts.set("", for: key, machine: scoped.machine); newTabOmnibars.release(scoped)
        launchImages.drop(launchImages.slot(key, machine: scoped.machine))
        seenLive.remove(scoped)
        forgetUnusedStores()
        stopCustomizationWhenUnused(); cloudPageOrigins.removeValue(forKey: scoped.key)
        // A page this release left with no owner (the pool's wait ended, a view a rekey replaced) closes now.
        scheduleOrphanSweep()
    }

    /// Lets go of the view state of tabs `store` listed and no longer lists, once it is connected
    /// with a live tree. While the daemon is away its tabs keep their views; a tab the tree has
    /// not listed yet (its creation just answered) is kept.
    func releaseGoneTabs(in store: DaemonStore) {
        guard store.liveTabListRevision != nil else { return }
        for entry in tabStores.entries where entry.value === store {
            let scoped = entry.key
            if store.liveTreeLists(tab: scoped.key) == true {
                seenLive.insert(scoped); openedInPane[scoped] = nil // a pane lists it now
            } else if seenLive.contains(scoped) {
                release(scoped.key, machine: scoped.machine)
            }
        }
        for entry in aliases.entries where tabStores[AgentTabKey(machine: entry.key.machine, key: entry.value)].map({ $0 === store }) == true && store.liveTreeLists(tab: entry.key.key) == false && ProvisionalTab.isProvisional(entry.key.key) {
            aliases.removeValue(forKey: entry.key)
        }
    }

    /// Tab `scoped`'s page with no chat takes one another device binds to the tab (a phone's first send; AgentPaneView.adoptWhenBound), while the view is that tab's: a moved one (``idlePage(for:leaving:take:)``, the pool) adopted it in another tab (ask-acaf57cddd).
    func followBound(_ scoped: AgentTabKey) { if sessions[scoped] == nil, let view = views[scoped] { view.adoptWhenBound({ [weak self, weak view] in guard let self, let view, views[resolvedKey(scoped)] === view else { return "" }; return record(for: scoped)?.record.session }, tab: scoped.key) { [weak self] in self?.sessions[scoped] = $0 } } }

    /// Follows tab `key` in `store`'s tree, so its view state goes when the tree drops it.
    func track(_ key: String, in store: DaemonStore, machine: String? = nil) {
        let scoped = tabKey(key, machine: machine)
        if tabStores[scoped] == nil { followBound(scoped) }
        tabStores[scoped] = store
        if store.liveTreeLists(tab: key) == true { seenLive.insert(scoped) }
        let id = ObjectIdentifier(store)
        guard watches[id] == nil else { return }
        // task-owner: stored in watches; cancelled once no tab belongs to the store
        watches[id] = Task { [weak self] in
            for await revision in ObservationStream({ store.liveTabListRevision }) where revision != nil {
                guard let self else { return }
                self.releaseGoneTabs(in: store)
            }
        }
    }

    private func forgetUnusedStores() {
        let used = Set(tabStores.values.map { ObjectIdentifier($0) })
        for id in watches.keys where !used.contains(id) {
            watches.removeValue(forKey: id)?.cancel()
        }
    }
}

/// A new agent chat tab that shows now and that the store is still creating.
final class AgentTabPending {
    /// The provisional tab's id and surface (the tab the pane shows until the store answers).
    let key: String
    let surface: SurfaceID
    var result: Task<AgentTabCreated, any Error>?

    init(key: String, surface: SurfaceID) {
        self.key = key
        self.surface = surface
    }

    /// The store's tab, once created.
    func value() async throws -> AgentTabCreated {
        guard let result else { throw CancellationError() }
        return try await result.value
    }
}

/// A refusal to open an agent chat tab, with its localized reason.
struct AgentTabRefusal: Error {
    let message: String
}

/// One owner of agent page liveness, keyed by tab (``AgentPageLiveness``): every live page is a tab's page or is
/// held by an owner that bounds it (the New Tab pool, the retirer, a standalone caller); a page none holds is an
/// orphan, closed by the sweep after a tab's release once it is out of sight.
extension AgentTabStore {
    /// How long after a tab's release the sweep runs: the release's own moves (the pool's recycle, the retirer's keep) are done.
    static let orphanSweepDelay: Duration = .seconds(1)

    /// The owner of each live page; nil: none (an orphan).
    func pageOwner() -> (AgentPaneView) -> AgentPageRole? {
        let tabPages = Set(views.values.map(ObjectIdentifier.init)), standalone = Set(standaloneViews.allObjects.map(ObjectIdentifier.init))
        return { [retirer = self.retirer, poolRole = self.poolRole] view in
            if tabPages.contains(ObjectIdentifier(view)) { return .tab }
            return retirer.role(of: view) ?? poolRole?(view) ?? (standalone.contains(ObjectIdentifier(view)) ? .standalone : nil)
        }
    }

    @discardableResult
    func sweepOrphans() -> Int { livePages.sweep(owner: pageOwner()) { [retirer = self.retirer] in retirer.retire($0) } }

    func scheduleOrphanSweep() {
        // wakeup-allow: one sweep per burst of tab releases; none while no tab closes.
        orphanSweep.schedule(after: Self.orphanSweepDelay) { @MainActor [weak self] in self?.sweepOrphans() }
    }
}
