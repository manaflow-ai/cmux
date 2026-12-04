import AppKit
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextBridge
import CmuxNextSettings
import CmuxNextFocus
import CmuxNextNotifications
import CmuxNextTabs

/// Tab lookups, the dock badge and the pane attention marks.
extension NotificationCenterService {
    /// The workspace focus of `controller` that the person sees: nil while a top page (History,
    /// Settings, the App Store) covers the workspace, whose focus model still names the pane
    /// underneath. Every "viewed" and "typed into" rule reads this, never the raw focus model.
    static func shownFocus(_ c: WindowController) -> FocusState.Resolved? { c.shownTopPage == nil ? c.focus.state.resolved : nil }
    /// The tab `c` shows in its focused pane: its content's, or a loading pane's shown tab (an agent chat whose page is not up yet, cmux#42210).
    func viewedTab(_ c: WindowController) -> String? { guard let r = Self.shownFocus(c) else { return nil }; if case let .emptyPane(p) = r { return c.content?.paneModel(key: p).flatMap(shownTab(of:)) }; return r.tab }

    /// The content tab of the window whose focus owns `window` (a Chromium
    /// page window resolves to its cmux window).
    func focusedTab(in window: NSWindow?) -> String? {
        guard let services, let window = CmuxApplication.accessibilityWindow(for: window) else { return nil }
        return services.windows.controllers.first { $0.window === window }.flatMap(viewedTab)
    }

    /// `window`'s focus is a terminal (not a page, address bar, or find bar).
    func isTerminalFocused(in window: NSWindow?) -> Bool {
        guard let services, let window = CmuxApplication.accessibilityWindow(for: window),
              let controller = services.windows.controllers.first(where: { $0.window === window }),
              case .terminal? = Self.shownFocus(controller) else { return false }
        return true
    }

    /// The tab is the focused content of the key window while cmux is active.
    func isViewed(_ tabID: String) -> Bool {
        guard let services, services.appActiveSource() else { return false }
        return services.windows.controllers.contains { ownsKey($0) && viewedTab($0) == tabID }
    }
    /// `c`'s window is key, or a window it owns is: a Chromium page (an agent chat) takes the key from it (cmux#42210).
    func ownsKey(_ c: WindowController) -> Bool { _ = viewedRevision; return c.focus.state.windowKey || c.window?.holdsKeyboard(key: services?.keyWindowSource()) == true }

    static func tab(id: String, in store: DaemonStore) -> TabModel? { // perf-hot: 0.1ms key-dispatch (every key-down: noteTyping)
        // The store's index: every keystroke looks its tab up here (noteTyping), so no walk over every tab.
        store.tab(id: id)
    }

    /// This Mac's daemon notification `id`'s banner id, or `machine`'s (DesktopNotifier.tabBannerID).
    func bannerID(of id: NotificationID, machine: String? = nil) -> String { DesktopNotifier.tabBannerID(id.rawValue, daemonPID: machine == nil ? services?.daemon.store.identity?.pid : nil, machine: machine) }
    /// The machine a tab banner of another machine names (`cmux-notification-<id>@<machine>`, cmux#66086); nil: this Mac's.
    static func bannerMachine(_ id: String?) -> String? { id.flatMap { $0.hasPrefix(DesktopNotifier.tabBannerPrefix) ? $0.split(separator: "@", maxSplits: 1).dropFirst().first.map(String.init) : nil } }
    /// A tab's banners, by machine: tab ids are each daemon's (a forked machine shares them).
    static func bannerKey(_ tab: String, machine: String?) -> String { machine.map { "\($0)/\(tab)" } ?? tab }
    /// The store a banner's tab is in: its machine's (nil once that machine left), else this Mac's.
    func store(ofBanner id: String?) -> DaemonStore? { Self.bannerMachine(id).map { services?.machines.daemon(machine: $0)?.store } ?? services?.daemon.store }

    func frontingTarget(for located: LocatedTab, machine: String?) -> (located: LocatedTab, machine: String?) {
        guard let services, let r = CloudFrontedNotificationRouter.frontingTarget(tabID: located.tab.id, machine: machine, localMachineID: services.machines.local.machineID, fronts: services.agentTabs.frontedChats, store: { services.machines.daemon(machine: $0)?.store }) else { return (located, machine) }
        return (LocatedTab(tab: r.tab, pane: r.pane, workspace: r.workspace), r.machine)
    }
    func frontingWorkspace(for workspace: WorkspaceModel?, machine: String?) -> WorkspaceModel? {
        guard let services, let workspace else { return nil }
        return CloudFrontedNotificationRouter.frontingWorkspace(workspaceID: workspace.id, machine: machine, fronts: services.agentTabs.frontedChats) { services.machines.daemon(machine: $0)?.store }
    }
    func frontedCloudTab(of tab: TabModel) -> (tab: TabModel, daemon: DaemonService)? {
        guard let services, let fronted = CloudFrontedChats.shown(by: tab, services: services) else { return nil }; return (fronted, services.machines.daemon(forTab: fronted))
    }

    func locate(surface: SurfaceID, in store: DaemonStore) -> LocatedTab? {
        guard let tab = store.tab(surface: surface), let pane = store.pane(containing: surface),
              let workspace = store.workspace(containing: pane.handle) else { return nil }
        return LocatedTab(tab: tab, pane: pane, workspace: workspace)
    }

    /// Each workspace adds its unread tab count, or 1 when that count is 0
    /// and the workspace is marked unread by hand: a mark adds nothing to a
    /// workspace that already has unread tabs (roughly the old app's count).
    /// Home's unread conversations (`homeUnread`, conversation ids) add one
    /// each, as Messages' Dock badge counts its unread; a conversation that a
    /// workspace tab shows with its own unread marker is already counted.
    /// The store keeps the counts per workspace (``DaemonStore/unreadTotals``): an observer of this
    /// count observes one value, never the tabs.
    static func unreadCount(_ store: DaemonStore?, homeUnread: [String] = []) -> Int {
        store?.unreadBadge(homeUnread: homeUnread) ?? Set(homeUnread).count
    }

    /// The badge count now: the store's unread tabs and Home's unread conversations.
    func currentUnreadCount() -> Int {
        let home = services?.home.unreadConversations ?? []
        return Self.unreadCount(services?.daemon.store, homeUnread: home.map(\.rawValue)) + (services?.machines.cloud.reduce(0) { $0 + $1.daemon.store.unreadBadge() } ?? 0) // and each Cloud machine's (cmux#66086)
    }

    /// Sets the Dock tile's unread count (``DockBadge``: written only when it changes, and again
    /// when the Dock icon comes back).
    func updateDockBadge(_ count: Int) {
        dockAttention.unreadChanged(count)
        dockBadge.show(preferences.dockBadge && count > 0 ? String(count) : nil)
    }

    /// The handoff driver over the local daemon and this Mac's install
    /// principal (`feed.adopt` is an install-only owner op).
    func makeFeedDriver(_ services: AppServices, principal: FeedInstallPrincipal) -> FeedHandoffDriver {
        let feed = services.feed
        let daemon = services.daemon
        func connection() throws -> DaemonConnection {
            guard let connection = daemon.connection else { throw DaemonError.notConnected }
            return connection
        }
        return FeedHandoffDriver(
            daemon: .init(
                serves: { daemon.isLocal && daemon.identity?.supports(DaemonCapability.feedLocalOwner.rawValue) == true },
                list: { state, unread in
                    try await connection().request(FeedLocalListRequest(state: state, unread: unread ? true : nil)).items
                },
                begin: { try await connection().request(FeedLocalHandoffBeginRequest(item: $0)).item },
                done: { try await connection().request(FeedLocalHandoffDoneRequest(item: $0, home: $1)).item },
                abort: { try await connection().request(FeedLocalHandoffAbortRequest(item: $0)).item }),
            owner: { path, body in try await principal.call(path, body) },
            isSignedIn: { [weak feed] in feed?.isSignedIn ?? false },
            installID: { principal.installID },
            policy: { [weak self] in self?.feedHandoffPolicy() ?? FeedHandoffPolicy(preferences: .init(), mutedWorkspaces: []) },
            since: Self.handoffSince)
    }

    /// The first time the driver ran for `install` (ms), kept per Mac: open
    /// items from before it stay local, so nothing the removed step-1 bridge
    /// already posted is adopted a second time.
    static func handoffSince(_ install: String) -> UInt64 {
        let key = "feed.handoff.since.\(install)"
        if let stored = UserDefaults.standard.object(forKey: key) as? NSNumber { return stored.uint64Value }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(NSNumber(value: now), forKey: key)
        return now
    }

    /// The handoff rules under the current settings. Muted workspaces are
    /// matched by durable key and by public id (`ws_…`, an item's context).
    /// Only the workspaces in normal windows now (not `WindowManager.isIncognito`)
    /// hand off, matched by key, public id or terminal (#31210).
    func feedHandoffPolicy() -> FeedHandoffPolicy {
        var muted = preferences.mutedWorkspaces, normal = Set<String>()
        for workspace in services?.daemon.store.workspaces ?? [] {
            if muted.contains(workspace.id), let resource = workspace.resourceID { muted.insert(resource.rawValue) }
            guard services?.windows.isIncognito(workspace: workspace.id) == false else { continue }
            let terminals = workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { $0.terminalResourceID?.rawValue }
            normal.formUnion([workspace.id] + [workspace.resourceID?.rawValue].compactMap { $0 } + terminals)
        }
        // Classified once the windows restored (crash leftovers discarded, ephemeral flags awaited) and the flags are known.
        let classified = services.map { services in
            (services.windows.restored || services.windows.restoreGaveUp)
                && (services.daemon.connection?.mirrorsSessionState != true || services.daemon.store.session.known)
        } ?? true
        return FeedHandoffPolicy(preferences: preferences, mutedWorkspaces: muted, normalWindows: services == nil ? nil : normal,
                                 classified: classified)
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Whether `workspace` is muted, and the key its sound rule is read under, on the machine that
    /// holds it (`machine`, else found by identity): a remote workspace's keys are qualified by
    /// machine, and a bare id an earlier build saved still counts (NotificationWorkspaceKey).
    func notificationKeys(of workspace: WorkspaceModel, machine: String? = nil) -> (muted: Bool, soundRule: String) {
        guard let services, let machine = machine
                ?? services.machines.daemons.first(where: { $0.store.workspace(id: workspace.id) === workspace })?.machineID else {
            return (preferences.mutedWorkspaces.contains(workspace.id), workspace.id)
        }
        let local = services.machines.local
        let localHolds = { (id: String) in local.store.workspace(id: id) != nil }
        let rules = preferences.sounds.workspaces
        return (preferences.workspaceMuted(machine: machine, workspace: workspace.id, localMachine: local.machineID, localHolds: localHolds),
                NotificationWorkspaceKey.ruleKey(machine: machine, workspace: workspace.id, localMachine: local.machineID,
                                                 hasRule: { rules[$0] != nil }, localHolds: localHolds))
    }

    /// Attention marks for `workspace`'s panes: every pane whose shown tab
    /// reads unread (``TabModel/showsUnread``: an unread notification or Mark
    /// as Unread, the value every unread dot reads; ``unreadRing(of:dismissed:)``),
    /// agent chats included, unless the workspace is muted or the style is `none`. As
    /// classic's ring lived on the notifying terminal, a pane showing a read
    /// tab (a Markdown file) draws none; the unread tab's dot marks it. The
    /// mark changes with the newest notification, so its animation restarts;
    /// its color is the notification source's override, if any.
    /// - Parameter shownTab: the tab id a window shows in the pane; nil
    ///   falls back to ``shownTab(of:)``.
    func attentionMarks(for workspace: WorkspaceModel,
                        shownTab: @MainActor (PaneModel) -> String? = { _ in nil }) -> [LayoutPaneID: AttentionMark] {
        let attention = DesignSettings.shared.attention
        let muted = notificationKeys(of: workspace).muted
        guard attention.style != .none, !muted else { return [:] }
        let key = highlightKey(for: workspace)
        let dismissed = dismissedHighlights[key] ?? 0
        var marks: [LayoutPaneID: AttentionMark] = [:]
        for screen in workspace.screens {
            for pane in screen.panes {
                guard let id = shownTab(pane) ?? self.shownTab(of: pane), let shown = pane.tabs.first(where: { $0.id == id }) else { continue }
                let fronted = frontedCloudTab(of: shown)?.tab
                let target = fronted ?? shown
                if readsOnSight(shown) { continue }
                // A chat that is thinking, on any machine, rings nothing (Leo, 2026-11-06). One whose turn ended rings
                // until the person goes into it, only with the opt-in agent chat ring (`notifications.attention.agentChats`).
                let targetKey = fronted.map { highlightKey(for: $0) } ?? key
                if let chat = target.agentSession, AgentTurnStateStore.shared.isWorking(chat, isChatMachine: { self.services?.machines.machineID(peer: $0) == targetKey.machine }) { continue }
                let agentChatLook = target.agentSession != nil && attention.rings(agentChat: true)
                if agentChatLook, key.machine == MachineRegistry.localID, let finished = agentFinished[shown.id] {
                    marks[LayoutPaneID(pane.id)] = AttentionMark(color: preferences.sources[.agent]?.color, generation: finished,
                                                                 agentChat: true, quiet: quietAgentFinishes.contains(shown.id))
                    continue
                }
                // An unread tab rings whatever kind it is, as its dot shows (cmux#34447): the
                // agent chat setting covers the turn-end ring above, never an owner-held unread
                // mark. A chat draws its own look when that is on, else the terminal look.
                let frontedDismissed = fronted.flatMap { tab in services?.machines.daemon(forTab: tab).store }.flatMap { s in fronted.flatMap { s.pane(holding: $0) }.flatMap { s.workspace(containing: $0.handle) } }.map { dismissedHighlights[highlightKey(for: $0)] ?? 0 }
                guard attention.rings(agentChat: agentChatLook),
                      let generation = unreadRing(of: target, dismissed: frontedDismissed ?? dismissed) ?? (fronted != nil ? unreadRing(of: shown, dismissed: dismissed) : nil) else { continue }
                // A marked tab with no notification has no source: the ring's own color.
                let color = target.hasUnread ? preferences.sources[source(of: target)]?.color
                    : (shown.hasUnread ? preferences.sources[source(of: shown)]?.color : nil)
                marks[LayoutPaneID(pane.id)] = AttentionMark(color: color, generation: generation, agentChat: agentChatLook)
            }
        }
        return marks
    }

    /// The generation of `tab`'s unread ring, or nil when it draws none: derived from the tab's
    /// unread state alone, so Mark as Unread rings and every read clears with no ring code of
    /// their own. An unread notification rings unless Dismiss Highlight hid it (`dismissed`, the
    /// workspace's newest dismissed notification id); a manual mark rings unless this mark was
    /// dismissed. A mark's generation sits above every notification id, so its ring restarts.
    func unreadRing(of tab: TabModel, dismissed: UInt64) -> UInt64? {
        guard tab.showsUnread else { return nil }
        if tab.hasUnread {
            let generation = tab.notification?.notification.rawValue ?? 1
            if generation > dismissed { return generation }
        }
        if tab.markedUnread, tab.markedUnreadGeneration > (dismissedMarks[highlightKey(for: tab)] ?? 0) {
            return Self.markRingBase | tab.markedUnreadGeneration
        }
        // An agent's "needs you here" mark (tab-attention-v1) rings until Dismiss Highlight hides
        // that request; a different owner-issued request rings again.
        guard tab.attention != nil, !ringHides.isHidden(tab, owner: highlightKey(for: tab)) else { return nil }
        return Self.markRingBase | Self.attentionRingBase | (tab.attentionGeneration & ~(Self.markRingBase | Self.attentionRingBase))
    }

    /// The bit a marked tab's ring generation carries, apart from notification ids.
    static let markRingBase: UInt64 = 1 << 63
    /// The bit an agent's attention ring carries, apart from manual marks.
    static let attentionRingBase: UInt64 = 1 << 62

    /// A viewed tab reads its notifications and needs-you requests at once (cmux#42210), so it draws no ring (a mark stays). A tab a strip press holds is no look yet: it rings until the click's mouse-up blinks it out (cmux#46908).
    func readsOnSight(_ t: TabModel) -> Bool {
        let target = frontedCloudTab(of: t)?.tab ?? t, machine = owner(of: t)?.machineID ?? services?.machines.local.machineID ?? MachineRegistry.localID
        return (reads(.focus, t) || (target !== t && reads(.focus, target))) && isViewed(t.id, onMachine: machine) && !viewHolds.contains(t.id)
    }
    /// Going into `t`'s pane by `trigger` reads its ring: it clears every reason the ring draws for, an unread notification, a needs-you request, a mark (a click) and a finished turn (`turn`), by the policy.
    func reads(_ trigger: NotificationTrigger, _ t: TabModel, turn: Bool = false) -> Bool { let p = NotificationPolicy(prefs: preferences), finished = turn && agentFinished[t.id] != nil && t.agentSession != nil && DesignSettings.shared.attention.rings(agentChat: true); return (t.hasUnread || t.attention != nil || t.markedUnread || finished) && (!t.hasUnread || p.clears(trigger, for: source(of: t))) && (!t.markedUnread || trigger == .click) && (t.attention == nil || p.clears(trigger, for: .agent)) && (!finished || p.clears(trigger, for: .agent)) }
    /// The person went into ringing `pane` (a focus, a click) in the window they look at, its keys or a loading chat's page not attached yet: read it now (cmux#46908). A press on this pane reads it by its click, after a strip press holds it; one elsewhere (a sidebar row) is no look at it.
    func readOnEntry(_ pane: LayoutPaneID, click: Bool, in content: WorkspaceContentController) -> Bool {
        guard let services, services.appActiveSource(), click || NSApp?.currentEvent.map({ [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains($0.type) && clickedTab(in: $0.window, at: $0.locationInWindow)?.pane == pane }) != true,
              let window = services.windows.controllers.first(where: { $0.content === content }), window.shownTopPage == nil, ownsKey(window) || services.windows.active === window && services.keyWindowSource().map({ services.windows.owner(of: $0) == nil }) == true,
              let model = content.paneModel(key: pane.rawValue), let id = shownTab(of: model), !viewHolds.contains(id), let tab = model.tabs.first(where: { $0.id == id }) else { return false }
        let trigger: NotificationTrigger = click ? .click : .focus
        let fronted = frontedCloudTab(of: tab)?.tab
        guard reads(trigger, tab, turn: true) || (fronted.map { reads(trigger, $0, turn: false) } ?? false) else { return false }
        interacted(trigger, tab: tab); return true
    }
    /// Of the panes in `removed` (their mark just went away), those the person went into, focus included (cmux#42210: its
    /// ring is read on sight, maybe before `interacted(.focus)`): their ring blinks out. Forgets `workspace`'s entry reads.
    func takeEntryReads(removed: Set<LayoutPaneID>, in workspace: WorkspaceModel) -> Set<LayoutPaneID> {
        guard case let onSight = !removed.isEmpty && DesignSettings.shared.attention.flashesOnEntry(.focus), !entryReads.isEmpty || onSight else { return [] }
        var entered: Set<LayoutPaneID> = []
        for pane in workspace.screens.flatMap(\.panes) {
            if removed.contains(LayoutPaneID(pane.id)), pane.tabs.contains(where: { entryReads.contains($0.id) || onSight && readsOnSight($0) }) { entered.insert(LayoutPaneID(pane.id)) }
            for tab in pane.tabs { entryReads.remove(tab.id) }
        }
        return entered
    }

    /// The tab `pane` shows: the selection of the window that shows it, else the daemon's default tab.
    func shownTab(of pane: PaneModel) -> String? {
        if let selected = services?.paneController(for: pane)?.stripModel.selectedID { return selected.rawValue }
        guard !pane.tabs.isEmpty else { return nil }
        return pane.tabs[min(max(pane.defaultTabIndex, 0), pane.tabs.count - 1)].id
    }

    /// Whether `workspace` draws an attention ring now (the Dismiss Highlight item shows only then).
    func hasHighlight(_ workspace: WorkspaceModel) -> Bool {
        !attentionMarks(for: workspace).isEmpty
    }

    private func highlightKey(for workspace: WorkspaceModel) -> HighlightKey {
        let daemon = services?.machines.daemons.first { $0.store.workspace(id: workspace.id) === workspace }
        return HighlightKey(machine: daemon?.machineID ?? MachineRegistry.localID,
                            session: daemon?.identity?.session, id: workspace.id)
    }

    func hideAttentionRing(of tab: TabModel) { ringHides.hide(tab, owner: highlightKey(for: tab)) }

    private func highlightKey(for tab: TabModel) -> HighlightKey {
        let daemon = services?.machines.daemon(forTab: tab)
        return HighlightKey(machine: daemon?.machineID ?? MachineRegistry.localID,
                            session: daemon?.identity?.session, id: tab.id)
    }

    /// Dismiss Highlight (cx-epgo): reads `workspace` as classic's dismiss did (cmux#42210): every
    /// unread notification, manual mark and agent request goes, so the tab dot, the row dot and the
    /// Dock badge clear with the ring, and each ring blinks out. The hide below keeps a ring hidden
    /// where a daemon cannot take the read, until a newer notification or mark comes.
    func dismissHighlight(_ workspace: WorkspaceModel) {
        let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
        let newest = tabs.filter(\.hasUnread).map { $0.notification?.notification.rawValue ?? 1 }.max() ?? 0
        let key = highlightKey(for: workspace)
        // A restarted daemon has new notification IDs; discard only that machine's old session.
        dismissedHighlights = dismissedHighlights.filter { $0.key.machine != key.machine || $0.key.session == key.session }
        dismissedMarks = dismissedMarks.filter { $0.key.machine != key.machine || $0.key.session == key.session }
        // Hide first (a refused read must not bring the ring back), then read and blink.
        for tab in tabs where tab.showsUnread || agentFinished[tab.id] != nil || frontedCloudTab(of: tab)?.tab.showsUnread == true {
            if key.machine == MachineRegistry.localID, agentFinished[tab.id] != nil { agentFinished[tab.id] = nil; quietAgentFinishes.remove(tab.id) }
            if tab.markedUnread { dismissedMarks[highlightKey(for: tab)] = tab.markedUnreadGeneration }
            if tab.attention != nil { hideAttentionRing(of: tab) }
            if DesignSettings.shared.attention.flashesOnRead { entryReads.insert(tab.id) }
            readDismissed(tab)
            if let (fronted, cloudDaemon) = frontedCloudTab(of: tab), fronted.showsUnread {
                if fronted.markedUnread { dismissedMarks[highlightKey(for: fronted)] = fronted.markedUnreadGeneration }
                if fronted.attention != nil { hideAttentionRing(of: fronted) }
                if fronted.hasUnread, let ws = cloudDaemon.store.pane(holding: fronted).flatMap({ cloudDaemon.store.workspace(containing: $0.handle) }) {
                    let fk = highlightKey(for: ws), fn = fronted.notification?.notification.rawValue ?? 1
                    if fn > (dismissedHighlights[fk] ?? 0) { dismissedHighlights[fk] = fn }
                }
                readDismissed(fronted)
            }
        }
        if workspace.markedUnread, let services { WorkspaceUnreadMark.set(false, on: [workspace], machines: services.machines) }
        if newest > (dismissedHighlights[key] ?? 0) { dismissedHighlights[key] = newest; note("highlight dismissed workspace=\(workspace.id) through=\(newest)") }
    }

    /// Reads `tab` on its own daemon: its notification (a remote one only with notification-ack-v1), manual mark and agent request.
    private func readDismissed(_ tab: TabModel) { guard let daemon = owner(of: tab) ?? services?.daemon else { return }; if tab.hasUnread, daemon.isLocal || daemon.supports(DaemonCapability.notificationAck.rawValue) { acknowledge(tab, owner: daemon) }; if tab.markedUnread { try? TabUnreadMark.set(false, tab: tab, daemon: daemon) }; if tab.attention != nil { try? TabUnreadMark.clearAttention(tab: tab, daemon: daemon) } }
}
