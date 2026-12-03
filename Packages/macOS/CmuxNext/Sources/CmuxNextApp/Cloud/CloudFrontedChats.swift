import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import enum CmuxNextHomeEngine.AgentPaneHostKind
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation

extension CloudFrontedChats {
    /// `tabs`' fronts, wired to `services`: kept in the app's defaults, a closed Mac tab's Cloud workspace closed on its
    /// machine, a Mac tab whose Cloud tab went drawn again in each pane that lists it, stale entries pruned at launch,
    /// and fronted Mac tabs redrawn whenever their Cloud machine reconnects or changes state.
    static func wire(_ tabs: AgentTabStore, services: AppServices) {
        let fronts = tabs.frontedChats
        fronts.defaults = { [weak services] in services?.cloud.move.ledger }
        fronts.closeCloud = { [weak services] front in
            guard let connection = services?.machines.session(front.machine)?.daemon.connection else { return }
            // task-owner: one close request; the workspace's row never showed, so nothing waits on it
            Task { _ = try? await connection.closeWorkspace(WorkspaceKey(rawValue: front.workspace)) }
        }
        // Its new page says the Cloud chat ended, the start's prompt back in its composer: never a blank chat (cmux#55066).
        // After the release that dropped the front: a show now would make the Mac tab's page inside that release.
        fronts.reshow = { [weak services] mac, cloud in
            if let tabs = services?.agentTabs, let seed = AgentPaneCloudStarted.endedSeed(tabs.pageChats.cloudStarted.removeValue(forKey: cloud), machine: services?.machines.session(cloud.machine)?.machine.title) { tabs.seeds[mac] = seed }
            // task-owner: one main hop; it shows nothing once the app's services went
            Task { [weak services] in if let services { showSelected(mac.key, services: services) } }
        }
        fronts.restore()
        fronts.installObservers(
            machine: CloudFrontedChatAvailability.observeMachines(
                snapshot: { [weak fronts, weak services] in guard let fronts, let services else { return [:] }; return observedMachines(fronts: fronts, services: services) },
                onChange: { [weak fronts, weak services] previous, current in
                    guard let fronts, let services else { return }
                    CloudFrontedChatAvailability.reconcile(
                        previous: previous, current: current,
                        clearAutoRetry: { fronts.clearAutoRetry(machine: $0); syncMetadata(onMachine: $0, services: services) },
                        dropMissingLiveTabs: { id, liveTabs in
                            for (_, front) in fronts.fronts(onMachine: id) where liveTabs[front.key] == false {
                                services.agentTabs.release(front.key, machine: front.machine)
                                fronts.gone(front.tab)
                            }
                        },
                        dropDeletedSeededTabs: { id in for (_, front) in fronts.fronts(onMachine: id) where services.agentTabs.pageChats.cloudStarted[front.tab] != nil { fronts.gone(front.tab) } },
                        redrawMachine: { id in for mac in fronts.macs(onMachine: id) { showSelected(mac.key, services: services) } },
                        syncTitles: { syncMetadata(onMachine: $0, services: services) }
                    )
                }
            ),
            prune: CloudFrontedChatAvailability.observePrune(
                revision: { [weak services] in services?.daemon.store.liveTabListRevision },
                onReady: { [weak fronts, weak services] in guard let fronts, let services else { return }; fronts.pruneMissingMacTabs(machine: services.daemon.machineID) { services.daemon.store.liveTreeLists(tab: $0) == true } }
            )
        )
    }

    private static func observedMachines(fronts: CloudFrontedChats, services: AppServices) -> [String: CloudFrontedChatMachineSnapshot] {
        let machineIDs = fronts.frontedMachineIDs; guard !machineIDs.isEmpty else { return [:] }; let cloud = services.cloud
        return Dictionary(uniqueKeysWithValues: machineIDs.map { id in
            let session = services.machines.session(id), store = session?.daemon.store, revision = store?.liveTabListRevision
            let keys = (store != nil && revision != nil) ? fronts.cloudTabKeys(onMachine: id) : []
            let liveTabs = Dictionary(uniqueKeysWithValues: keys.map { ($0, store?.liveTreeLists(tab: $0) == true) })
            let liveTitles = Dictionary(uniqueKeysWithValues: keys.compactMap { k in store?.tab(id: k).flatMap(persistableTitle).map { (k, $0) } })
            return (id, CloudFrontedChatMachineSnapshot(listLoaded: cloud.hasLoadedCurrentMachines, listed: cloud.listedMachineIDs.contains(id), signedIn: cloud.isSignedIn, restoring: cloud.auth.isRestoring, hasSession: session != nil, status: session?.machine.shownStatus, linkPhase: session?.linkPhase, linkEnded: session?.linkEnded, resuming: session?.resuming ?? false, connected: session?.daemon.connection != nil, liveTabListRevision: revision, liveTabs: liveTabs, liveTitles: liveTitles))
        })
    }

    /// Notice shown in a Mac tab fronting `front` when the Cloud chat's page is unavailable, requesting a reconnect when running and disconnected.
    static func unavailableNotice(for mac: AgentTabKey, front: Front, services: AppServices) -> CloudFrontedChatNoticeView {
        let tabs = services.agentTabs; if tabs.tabStores[mac] == nil, let (_, store) = tabs.record(for: mac) { tabs.track(mac.key, in: store, machine: mac.machine) }
        let fronts = tabs.frontedChats, session = services.machines.session(front.machine); var retryingNow = false
        if let session, session.daemon.connection == nil, session.machine.status.isLive, !session.resuming {
            if session.linkEnded != nil { if !session.linkRefusal.refused, fronts.claimAutoRetry(machine: front.machine) { retryingNow = true; session.retry() } } else { session.connect(origin: .user) }
        }
        let liveTabMissing = session.map { $0.daemon.store.liveTabListRevision != nil && $0.daemon.store.liveTreeLists(tab: front.key) == false } ?? false
        let state = CloudFrontedChatAvailability.state(machineName: session?.machine.title ?? services.machines.machineName(front.machine), hasSession: session != nil, status: session?.machine.shownStatus, resuming: session?.resuming ?? false, connected: session?.daemon.connection != nil, linkEnded: session?.linkEnded != nil && !retryingNow, liveTabMissing: liveTabMissing, signedIn: services.cloud.isSignedIn, restoring: services.cloud.auth.isRestoring, listLoaded: services.cloud.hasLoadedCurrentMachines, listed: services.cloud.listedMachineIDs.contains(front.machine))
        return CloudFrontedChatAvailability.notice(for: state, onResume: { [weak session] in session?.attach(origin: .user) }, onReconnect: { [weak session] in session?.retry() }, onNewTab: { [weak fronts] in fronts?.gone(front.tab) })
    }

    /// The page of Mac tab `mac` while it shows Cloud chat `front` in place: the Cloud tab's own page. The Mac tab
    /// stays tracked in its store, so its close ends the chat (``AgentTabStore/release(_:machine:)``).
    static func view(of mac: AgentTabKey, _ front: Front, in tabs: AgentTabStore) -> AgentPaneView? {
        if tabs.tabStores[mac] == nil, let (_, store) = tabs.record(for: mac) { tabs.track(mac.key, in: store, machine: mac.machine) }
        return tabs.view(for: front.key, machine: front.machine)
    }

    /// A show of the Cloud workspace whose chat Mac tab `mac` shows in place: the Mac tab's workspace shows, with that
    /// tab selected. The Cloud workspace never joins a window or the sidebar.
    static func show(_ mac: AgentTabKey, in state: WindowState, from origin: ShowOrigin, windows: WindowManager) {
        let services = windows.services
        guard let workspace = services.workspaceID(ofTab: mac.key), !services.agentTabs.frontedChats.workspaceIDs.contains(workspace) else { return }
        windows.show(workspaceID: workspace, in: state, from: origin)
        services.agentTabs.selectInPaneScoped(mac)
    }

    /// Draws tab `key` again in each pane whose strip lists it.
    static func showSelected(_ key: String, services: AppServices) {
        for controller in services.windows.controllers {
            for pane in controller.content?.panes.values.map({ $0 }) ?? [] where pane.currentTabKey == key { pane.showSelected() }
        }
    }
}

extension CloudFrontedChats {
    /// The Cloud tab Mac tab `tab` shows in place, as its machine's store lists it (nil once that machine is gone).
    static func shown(by tab: TabModel, services: AppServices) -> TabModel? {
        let tabs = services.agentTabs
        guard !tabs.frontedChats.isEmpty, let machine = tabs.daemonListing(tab)?.machineID,
              let front = tabs.frontedChats.front(of: AgentTabKey(machine: machine, key: tab.id)) else { return nil }
        return services.machines.session(front.machine)?.daemon.store.tab(id: front.key)
    }

    /// Fallback title for a Mac tab fronting a Cloud chat whose machine isn't connected yet,
    /// preferring the persisted chat title, then a clean machine name (never raw `lease-…` IDs), else "Cloud Chat".
    static func fallbackTitle(for tab: TabModel, services: AppServices) -> String? {
        let tabs = services.agentTabs
        guard !tabs.frontedChats.isEmpty, let machine = tabs.daemonListing(tab)?.machineID,
              let front = tabs.frontedChats.front(of: AgentTabKey(machine: machine, key: tab.id)) else { return nil }
        if let title = front.title, !title.isEmpty { return title }
        return CloudFrontedChatAvailability.displayMachineName(services.machines.machineName(front.machine)) ?? "Cloud Chat"
    }

    /// Synthesized record and daemon for a fronted Cloud chat whose machine hasn't connected its live daemon
    /// tree yet (e.g. paused across a relaunch), so `AgentTabStore.view(for:machine:)` can open the real chat
    /// pane directly on its local disk tail (`AgentPaneTailDisk`) or Cloud saved copy (`CloudSavedChat`)
    /// without waking the VM or showing the paused notice wall.
    static func offlineChat(for key: AgentTabKey, services: AppServices) -> (record: AgentSessionRef, daemon: DaemonService, surface: UInt64)? {
        let tabs = services.agentTabs
        guard let front = tabs.frontedChats.front(forCloudTab: key),
              let sessionID = tabs.sessions[tabs.resolvedKey(key)] ?? front.session, !sessionID.isEmpty,
              let cloudSession = services.machines.session(front.machine),
              cloudSession.daemon.store.liveTabListRevision == nil else { return nil }
        let host = front.host ?? AgentTabStore.registryHost(of: cloudSession.daemon) ?? (AgentTabRemoteStart.registryPrefix + front.machine)
        let hostName = AgentMachineDisplayName.clean(cloudSession.machine.title)
        let record = AgentSessionRef(host: host, hostName: hostName, session: sessionID, harness: nil)
        return (record: record, daemon: cloudSession.daemon, surface: front.surface ?? 0)
    }

    /// Syncs persisted `session`, `host`, `surface`, and `title` for every fronted tab on `machineID` once its
    /// daemon store has a live tree, including legacy fronts saved before those fields existed.
    static func syncMetadata(onMachine machineID: String, services: AppServices) {
        guard let session = services.machines.session(machineID) else { return }
        let store = session.daemon.store, tabs = services.agentTabs, fronts = tabs.frontedChats
        for (_, front) in fronts.fronts(onMachine: machineID) {
            let tab = store.tab(id: front.key)
            fronts.updateMetadata(forCloudTab: front.tab, session: tabs.sessions[front.tab] ?? tab?.agentSession?.session,
                                  host: tab?.agentSession?.host ?? AgentTabStore.registryHost(of: session.daemon),
                                  surface: tab?.surface.rawValue, title: tab.flatMap { persistableTitle(of: $0) })
        }
    }

    /// User-meaningful title of a fronted Cloud tab suitable for persisting across relaunches (never generic placeholders).
    static func persistableTitle(of tab: TabModel) -> String? {
        let candidate = tab.name ?? tab.agentSession.flatMap { AgentTurnStateStore.shared.title(for: $0) }
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != AgentPaneModel.tabTitle, trimmed != Strings.untitledBrowser else { return nil }
        return trimmed
    }
}

extension CloudStartChat {
    /// This Mac's tab `tab`, when a Cloud start from it turns it into the chat in place, with the chat's `workspace`
    /// held out of every window from now; nil for a tab of another machine, whose start opens the chat's workspace.
    @MainActor static func frontsInPlace(_ tab: TabModel, workspace: String, services: AppServices) -> AgentTabKey? {
        guard let daemon = services.agentTabs.daemonListing(tab), daemon.isLocal else { return nil }
        services.agentTabs.frontedChats.hold(workspace)
        return AgentTabKey(machine: daemon.machineID, key: tab.id)
    }

    /// Mac tab `mac` shows the started chat `front` from now on: its own page goes, and each pane listing it draws the chat's.
    @MainActor static func front(_ mac: AgentTabKey, with front: CloudFrontedChats.Front, services: AppServices) {
        let tabs = services.agentTabs
        var enriched = front
        let cloudSession = services.machines.session(front.machine)
        let liveTab = cloudSession?.daemon.store.tab(id: front.key)
        if enriched.session == nil { enriched.session = tabs.sessions[front.tab] ?? liveTab?.agentSession?.session }
        if enriched.host == nil { enriched.host = liveTab?.agentSession?.host ?? cloudSession.flatMap { AgentTabStore.registryHost(of: $0.daemon) } }
        if enriched.surface == nil { enriched.surface = liveTab?.surface.rawValue }
        if enriched.title == nil { enriched.title = liveTab.flatMap { CloudFrontedChats.persistableTitle(of: $0) } }
        tabs.release(mac.key, machine: mac.machine)
        tabs.frontedChats.front(mac, with: enriched)
        CloudFrontedChats.showSelected(mac.key, services: services)
    }
}

/// A Cloud chat's Terminal and Browser on its Cloud machine (``CloudChatToolRoute``, cmux#55413).
extension CloudFrontedChats {
    /// Opens tool `kind` of chat tab `chat` on its Cloud machine: true once routed there (a refusal says why), nil
    /// for a chat that is not a Cloud machine's or a tool its own pane opens on the machine already. `typing`: text the
    /// terminal types once made (a New Tab page's `!command`).
    static func openTool(_ kind: RightColumnPlacement.Kind, chat: AgentTabKey, cwd: String?, typing: String? = nil, url: URL? = nil,
                         splitDown: Bool = false, onOpened: (@MainActor () -> Void)? = nil, services: AppServices) -> Bool? {
        guard let session = services.machines.session(chat.machine) else { return nil }
        let fronts = services.agentTabs.frontedChats, mac = fronts.mac(showing: chat)
        switch CloudChatToolRoute.resolve(kind == .browser ? .browser : kind == .terminal ? .terminal : .other, onCloud: true, shownOnThisMac: mac != nil) {
        case .asLocal:
            return nil
        case .browserBeside:
            guard let mac, openBrowser(machine: session.daemon, beside: mac, url: url, onOpened: onOpened, services: services) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return true }
        case .terminalBeside:
            guard let mac, let (_, pane) = services.locateTab(mac.key, onMachine: mac.machine), let source = services.paneController(for: pane) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return true }
            let run = { (target: PaneController, dir: SplitDirection?, placed: (@MainActor (SurfaceID) -> Void)?, done: (@MainActor (SurfaceID?) -> Void)?) -> Bool in
                if let failure = services.remoteTerminals.openTerminal(on: session.daemon, in: target.pane, home: target.daemon, cwd: cwd, splitting: dir, typing: typing, placed: placed, finished: { surface in done?(surface); if surface != nil { onOpened?() } }) { services.registry.refuse(failure: failure); return false }
                return true
            }
            _ = splitDown ? run(source, .down, nil, nil) : services.linkOpener.open(from: source, besideChat: true, kind: .terminal, opening: .tool, split: { run($0, $1, nil, $2) }) { run($0, nil, $1, nil) }
        }
        return true
    }

    /// Where chat tab `chat`'s header Files opens: this Mac's tree for a chat here; for a Cloud or SSH chat, its
    /// machine's tree, read through that machine's daemon (never this Mac's folder), beside the Mac tab that shows the
    /// chat in place when one does. Nil when the chat names no machine this Mac reaches.
    static func filesPlace(_ chat: AgentTabKey, services: AppServices) -> (link: AgentPaneGitLink, machine: DaemonService?, beside: String)? {
        guard let link = services.agentTabs.gitLinkScoped?(chat),
              let (tab, _) = chat.machine.isEmpty ? services.locateTab(chat.key) : services.locateTab(chat.key, onMachine: chat.machine) else { return nil }
        // This Mac's tree only for a chat an acpmux of this Mac runs (any of its install hosts, or a Chief home's subagent),
        // listed here: never a chat whose folder is another host's path.
        if link === services.agentGit.local {
            guard services.machines.daemon(forTab: tab).isLocal, let record = tab.agentSession, services.agentTabs.hostKind(record, listedHere: true) != .remote else { return nil }
            return (link, nil, chat.key)
        }
        guard let daemon = try? services.machines.agentDaemon(forTab: tab) else { return nil }
        return (link, daemon, services.agentTabs.frontedChats.mac(showing: chat)?.key ?? chat.key)
    }

    /// A cmux browser beside Mac tab `mac` (showing a Cloud chat in place) whose localhost is `machine`'s.
    static func openBrowser(machine: DaemonService, beside mac: AgentTabKey, url: URL? = nil, onOpened: (@MainActor () -> Void)? = nil, services: AppServices) -> Bool {
        guard let (_, pane) = services.locateTab(mac.key, onMachine: mac.machine), let source = services.paneController(for: pane) else { return false }
        return openBrowser(machine: machine, in: source, besideChat: true, url: url, onOpened: onOpened, services: services)
    }
    static func openBrowser(machine: DaemonService, in source: PaneController, besideChat: Bool, split: SplitDirection? = nil, url: URL? = nil, onOpened: (@MainActor () -> Void)? = nil, services: AppServices) -> Bool {
        if let reason = services.cache.browserTabs.cefUnavailableReason() { services.registry.refuse(reason); return true }
        let cef = BrowserEngineTag.cef.rawValue, focus: FocusState.Target = url == nil ? .addressBar : .content, route = services.remoteLocalhost.route(daemon: machine, workspace: nil, engine: .cef)
        guard case .machine = route else {
            let notice = RemoteStrings.browserRunsOnThisMac(services.remoteTerminals.sessionName(of: machine), route: route)
            _ = placeBrowser(in: source, besideChat: besideChat, split: split, focusing: focus, services: services) { target, placed in target.newBrowserTab(url: url, engine: cef, background: placed != nil, notice: notice, placementOwner: placed != nil) { placed?($0); onOpened?() } }
            return true
        }
        let profile = source.signInProfile(), localhost = services.remoteLocalhost, id = machine.machineID
        makeBoundPage(for: machine, url: url, profile: profile.engine, services: services) { [weak source] page in
            guard let source else { return page.close() }
            var handed = false
            let opened = placeBrowser(in: source, besideChat: besideChat, split: split, focusing: focus, services: services) { target, placed in
                handed = true; localhost.expectPage(page, machine: id)
                let made = target.newBrowserTab(url: url, engine: cef, adopting: page, background: placed != nil, profile: profile.wire, placementOwner: placed != nil) { placed?($0); onOpened?() }
                if !made { page.close() }; return made
            }
            if !opened, !handed { page.close() }
        }
        return true
    }
    static func openWebLinkIfCloud(_ url: URL, from source: PaneController?, background: Bool, revealing: Bool, adopting page: (any BrowserTab)?, prepare: (@MainActor () -> Bool)?, profile: String?, shownHere: (@MainActor (SurfaceID) -> Void)? = nil, services: AppServices?) -> Bool {
        guard page == nil, prepare == nil, profile == nil, shownHere == nil, let source, let services, let cloud = cloudChat(shownBy: source.selectedTab, services: services), let session = services.machines.session(cloud.machine), CloudChatFocus.routesBrowserScheme(url.scheme) else { return false }
        if let reason = services.cache.browserTabs.cefUnavailableReason() { services.registry.refuse(reason); return true }
        let signIn = source.signInProfile(), localhost = services.remoteLocalhost, id = session.daemon.machineID
        makeBoundPage(for: session.daemon, url: url, profile: signIn.engine, services: services) { [weak source] made in
            guard let source, services.linkOpener.openWeb(url, from: source, background: background, reusesTab: false, revealing: revealing, adopting: made, profile: signIn.wire, prepare: { localhost.expectPage(made, machine: id); return true }) else { return made.close() }
        }
        return true
    }
    static func handleBoundIntent(_ intent: BrowserTabIntent, openerKey: String, page: any BrowserTab, services: AppServices, place: @escaping @MainActor (URL, BrowserNewTabDisposition, any BrowserTab) -> Void) -> Bool {
        guard let bound = services.remoteLocalhost.boundMachine(ofTab: openerKey) else { return false }
        if case .adoptTab(let child, _) = intent { services.remoteLocalhost.expectPage(child, machine: bound); return false }
        guard case .openURL(let url, let disposition) = intent, CloudChatFocus.routesBrowserScheme(url.scheme) else { return false }
        guard let cloud = services.machines.session(bound) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return true }
        makeBoundPage(for: cloud.daemon, url: url, profile: page.profileID, services: services) { child in services.remoteLocalhost.expectPage(child, machine: bound); place(url, disposition, child) }
        return true
    }
    static func inheritBoundTab(child: SurfaceID, openerTabID: String, services: AppServices) {
        if let childKey = services.locateTab(surface: child)?.id, services.remoteLocalhost.inheritBinding(from: openerTabID, to: childKey) { services.cache.pageInstalls.bump([childKey], installed: false) }
    }
    private static func makeBoundPage(for machine: DaemonService, url: URL?, profile: BrowserProfileID, services: AppServices, then: @escaping @MainActor (any BrowserTab) -> Void) {
        let localhost = services.remoteLocalhost, cache = services.cache
        // task-owner: one Cloud-bound CEF page built and handed to `then`; ends once handed over.
        Task {
            guard let config = await localhost.boundConfiguration(for: machine, url: url, base: BrowserTabConfiguration(profile: profile, navigationGuard: .noLoopback)) else {
                let route = localhost.route(daemon: machine, workspace: nil, engine: .cef)
                if case .machine = route { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected) } else { services.registry.refuse(RemoteStrings.browserRunsOnThisMac(services.remoteTerminals.sessionName(of: machine), route: route)) }
                return
            }
            do { then(try await cache.makeCEFTab(config)) } catch { services.registry.refuse(CloudStrings.errorText(error)) }
        }
    }
    private static func placeBrowser(in source: PaneController, besideChat: Bool, split: SplitDirection?, focusing: FocusState.Target, services: AppServices, make: @escaping LinkOpener.Make) -> Bool {
        if besideChat { return services.linkOpener.open(from: source, besideChat: true, kind: .browser, opening: .tool, focusing: focusing, make) }
        guard let split else { return make(source, nil) }
        let handle = source.pane.handle, daemon = source.daemon, edge: PaneEdge = split == .right ? .right : .bottom
        // task-owner: one split move for the newly opened browser tab; ends when the daemon answers.
        return make(source) { [weak source] surface in Task { [weak source] in guard let conn = daemon.connection else { return }; _ = try? await conn.moveTabToSplit(surface, pane: handle, edge: edge, keepFocus: false); source?.workspace?.expectFocus(on: surface, target: focusing, generation: nil) } }
    }
}
