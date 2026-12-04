import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFloating
import CmuxNextKeys
import CmuxNextMobileHost
import CmuxNextNotifications
import CmuxNextSettings
import CmuxNextTerminal
import CmuxNextWakeups
import Observation
import CmuxNextFocus

/// Notifications in the app (plans/cmux-next/notifications.md). The daemon
/// owns every notification and its unread marker; this service reacts to
/// new ones (attention ring, banner, sound, timeout) and acknowledges them
/// through `ack-tab-notifications` when `NotificationPolicy` says an
/// interaction read them, on the daemon that holds the tab (plans/cmux-next/notification-rings.md).
@MainActor
@Observable
final class NotificationCenterService {
    /// `notifications.*` from cmux.json (the mute action updates it at once).
    var preferences = NotificationPreferences() {
        didSet { CmuxToastCenter.shared.styles.configure(preferences.toastStyle); soundGate.apply(preferences.sounds) }
    }
    /// A dismissal belongs to one daemon session, never another machine with the same IDs.
    typealias HighlightKey = NotificationOwnerKey

    /// Newest notification / manual-mark generation dismissed for each owning resource.
    var dismissedHighlights: [HighlightKey: UInt64] = [:]
    var dismissedMarks: [HighlightKey: UInt64] = [:]
    /// The agent requests whose ring the person hid (going in, Dismiss Highlight), kept by request, not tab model.
    let ringHides = AttentionRingHides()
    /// The Needs you banners of tabs an agent marked (`AttentionBanners`; this service is its host).
    @ObservationIgnored private(set) lazy var attention = AttentionBanners(host: self)
    @ObservationIgnored weak var services: AppServices?
    /// Bumped when a window's settled focus changes: the viewed-tab rules
    /// (`followViewedProgramStatus`) re-read which tabs are viewed.
    private(set) var viewedRevision: UInt64 = 0
    /// The tabs viewed at the last viewed-tab pass: a tab marked unread
    /// (Mark Tab Unread) clears when it comes into view, not while it stays.
    @ObservationIgnored var viewedTabIDs: Set<String> = []
    /// Tabs read because the person went into their pane (a click, a key, an
    /// open), until the layout takes them for the ring's dismiss flash.
    @ObservationIgnored var entryReads: Set<String> = []
    /// A press on a pane's tab strip, read on its mouse-up unless it dragged
    /// (`NotificationCenterService+StripPress`).
    @ObservationIgnored var stripPress: StripPress?
    /// Tabs a strip press picked up, whose focus is not a look until the person's next input
    /// (`NotificationCenterService+StripPress`).
    @ObservationIgnored var viewHolds: Set<String> = []
    /// Whether the left button is still down, and where the pointer is (screen coordinates);
    /// tests stand in for the hardware.
    @ObservationIgnored var leftButtonIsDown: @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    @ObservationIgnored var pointerLocation: @MainActor () -> NSPoint = { NSEvent.mouseLocation }
    /// Agent chat tabs whose turn ended, by the generation of their ring: the pane rings until
    /// the person goes into it (acpmux reads a turn that ends in a shown chat at once, so no
    /// notification marks it). Observed: the attention marks follow it.
    var agentFinished: [String: UInt64] = [:]
    /// Ring generations for ``agentFinished``, above any notification id, so a new finish
    /// restarts the ring's arrival and never equals a notification's mark.
    @ObservationIgnored private var agentFinishGeneration: UInt64 = 1 << 62
    /// When an agent chat's ring last pulsed, for coalescing a burst of turn ends.
    @ObservationIgnored private var lastAgentPulse: ContinuousClock.Instant?
    /// Agent chats whose ring arrives at rest, with no pulse: a later finish in a burst.
    @ObservationIgnored var quietAgentFinishes: Set<String> = []
    /// The Mac tab of a Cloud chat whose arrival runs now (``arriveFronted(_:mac:machine:visibility:)``); an
    /// acknowledgement of it during the arrival clears it, so it is marked unread only when it was not read on sight.
    @ObservationIgnored var frontedArrival: String?
    /// Marks the Mac tab of a Cloud chat unread (``TabUnreadMark``): its dot, its workspace row's dot and its pane's ring.
    @ObservationIgnored var markFrontedUnread: @MainActor (TabModel) -> Void = { _ in }
    @ObservationIgnored let desktop = DesktopNotifier()
    /// A passkey request's banner was clicked (its request id): the passkey hand-off answers it
    /// (plans/cmux-next/agent-browser-passkey-DESIGN.md 3.2).
    @ObservationIgnored var onPasskeyBanner: ((String) -> Void)?
    /// Pages' click handlers of their web notifications' banners.
    @ObservationIgnored let webNotificationClicks = WebNotificationClicks()
    private nonisolated struct TypingTarget: Hashable {
        var machine: String
        var tab: String
    }
    @ObservationIgnored private var lastKeystroke: [TypingTarget: ContinuousClock.Instant] = [:]
    /// `timeout` dismissal deadlines per tab id (one-shot `DemandTimer`s).
    @ObservationIgnored private var timeouts: [String: DemandTimer] = [:]
    /// OSC 7501 alerts held until their record arrives, by notification id
    /// (`NotificationCenterService+ProgramStatus`).
    @ObservationIgnored var heldProgramAlerts: [UInt64: Task<Void, Never>] = [:]
    /// Banner ids posted per tab id, withdrawn once the tab is read.
    @ObservationIgnored private var banners: [String: [String]] = [:]
    @ObservationIgnored let finishedBursts = FinishedBannerBursts()
    /// Every sound cmux plays passes here (burst cooldown, player; `notifications.sounds`); tests pass a recorder.
    @ObservationIgnored var soundGate = NotificationSoundGate()
    /// The Chief pet's notices (`NotificationCenterService+ChiefPet`); nil while it is off.
    @ObservationIgnored var chiefPet: ChiefPetController?
    @ObservationIgnored let followers = DaemonNotificationFollowers() // this Mac's and each Cloud machine's notifications (cmux#66086)
    /// The Dock icon's unread badge (`notifications.dockBadge`), shown again when the icon returns.
    @ObservationIgnored let dockBadge = DockBadge(tile: AppDockTile())
    /// `notifications.dockBounce`: the running bounce, ended when nothing is unread.
    @ObservationIgnored let dockAttention = DockAttention()
    /// Hands the daemon's local feed items to the cloud owner (feed.md 9.1).
    @ObservationIgnored var feedDriver: FeedHandoffDriver?
    /// Agent permission prompts to the person's feed, while
    /// `feed.agentPermissionPrompts` is on (cx-aocz).
    @ObservationIgnored var permissionBridge: AcpmuxPermissionFeedBridge?
    /// Agent chat approval banners (cx-kz6m0.2) and this Mac's `install:<id>` they need.
    @ObservationIgnored let approvals = AgentApprovalBanners()
    @ObservationIgnored var localAgentHost: @MainActor () -> String? = { nil }
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    /// Workspace statuses `followStatusRuns` examined since start: what a status change costs it
    /// (tests read it; it must follow the workspaces whose status changed, not the session).
    @ObservationIgnored var statusRunVisits = 0
    /// Recent arrivals and what was decided (for `debug.notifications`).
    @ObservationIgnored private(set) var log: [String] = []
    /// Showcase captures seed the real daemon ledger without showing banners
    /// or prompting for system authorization at launch.
    @ObservationIgnored var desktopPostingEnabled = true
    /// When a banner shows an agent's last message (`notifications.showPreviews`, like macOS's
    /// Show Previews), and the screen lock it reads; tests pin both.
    var previews: NotificationPreviews {
        get { preferences.showPreviews }
        set { preferences.showPreviews = newValue }
    }
    /// What each banner says: where, who and state, what (`NotificationBannerFormatter`).
    @ObservationIgnored var bannerFormatter = NotificationBannerFormatter()
    @ObservationIgnored var screenLocked: () -> Bool = { NotificationPreviews.screenIsLocked }
    /// The deadline clock; tests inject their own.
    @ObservationIgnored var clock: any Clock<Duration> = ContinuousClock()
    /// The languages banner titles the app writes are in (OSC 7501 alerts, cx-6so.36.8); tests pick one.
    @ObservationIgnored var localizations: [String] = Bundle.main.preferredLocalizations
    /// Ghostty's `desktop-notifications`: off reads terminal notifications
    /// at once, as Ghostty then posts none (read per arrival, so a config
    /// reload applies).
    @ObservationIgnored var terminalNotificationsEnabled: @MainActor () -> Bool = {
        GhosttyRuntime.shared.desktopNotificationsEnabled
    }
    private static let logLimit = 64

    // The Dock badge watcher owns an NSRunningApplication KVO token. Cancel
    // every watcher before this service goes away so AsyncStream terminates
    // and invalidates that token while the observed application still exists.
    nonisolated deinit {
        tasks.forEach { $0.cancel() }
    }

    func start(services: AppServices) {
        self.services = services
        AgentTurnStateStore.shared.onTurnEnded = { [weak self] session in self?.agentTurnEnded(session: session) }
        markFrontedUnread = { [weak services] tab in
            guard let daemon = services?.daemon else { return }
            try? TabUnreadMark.set(true, tab: tab, daemon: daemon)
        }
        ProgramStatusSeenStore.shared.persist(to: .standard)
        desktopPostingEnabled = !services.environment.showcase
        let feed = services.feed
        let principal = FeedInstallPrincipal(identity: services.cloud.installIdentity, baseURL: feed.apiBaseURL,
                                             configuration: services.cloud.auth.configuration,
                                             machineIO: { [weak services] in services?.cloud.auth.machineIO })
        let driver = makeFeedDriver(services, principal: principal)
        feedDriver = driver
        // The install id comes with the first install token: at launch and at each sign-in.
        tasks.append(Task { [weak feed] in
            for await signedIn in ObservationStream({ feed?.isSignedIn ?? false }) where signedIn { principal.refresh() }
        })
        // At activation (launch, sign-in, the first install token, a daemon
        // that starts serving the capability) one pass rebuilds the queue (B3).
        tasks.append(Task {
            // A trigger: an input change while active (a daemon restart, a new install id, the daemon's ephemeral flags
            // becoming known, which a pass waits for: #31210) rebuilds the queue again.
            let session = services.daemon.store.session
            for await active in ObservationStream({ ObservationTrigger((driver.isActive, session.known)) }) where active.value.0 { driver.run() }
        })
        tasks.append(followPermissionBridge(services, principal: principal))
        tasks.append(FeedNeedsYouPhone.follow(feed: feed, iphone: services.iphone))
        desktop.onOpen = { [weak self] id, surface in
            if id == IPhonePairNotices.id { try? self?.services?.settingsWindow.show(section: nil, route: IPhonePairNotices.settingsRoute); return }
            if let request = AppBrowserPasskeyHost.requestID(banner: id) { self?.onPasskeyBanner?(request); return }
            if KeyRequests.isBanner(id) { try? self?.services?.settingsWindow.show(section: nil, route: KeyRequests.settingsRoute); return }
            if self?.services?.agentTabs.pageChats.openNotice(banner: id) == true { return }
            if self?.attention.show(banner: id) == true { return }
            self?.open(surface: surface.map(SurfaceID.init(rawValue:)), banner: id)
            self?.webNotificationClicks.run(bannerID: id)
        }
        desktop.onOpenTab = { [weak self] id, surface in self?.open(surface: surface.map(SurfaceID.init(rawValue:)), banner: id) }
        desktop.onReply = { [weak self] id, surface, text in
            self?.reply(banner: id, surface: surface.map(SurfaceID.init(rawValue:)), text: text)
        }
        desktop.onMarkRead = { [weak self] id, surface in
            guard let self, let store = self.store(ofBanner: id) else { return }
            self.markRead(banner: id, surface: surface.map(SurfaceID.init(rawValue:)), in: store)
        }
        followApprovals(services)
        let store = services.daemon.store, arrived: @MainActor (DaemonNotification, DaemonService) -> Void = { [weak self] in self?.arrived($0, from: $1) }
        // A Cloud chat's turn ends and `cmux notify` land in its machine's store: heard as this Mac's are (cmux#66086).
        tasks.append(Task { [followers] in for await _ in ObservationStream({ services.machines.cloud.map { ObjectIdentifier($0.daemon) } }) { followers.sync([services.daemon] + services.machines.cloud.map(\.daemon), arrived: arrived) } })
        tasks.append(followViewedProgramStatus(store))
        tasks.append(followStatusRuns(store))
        tasks.append(followNotificationLedger(services.daemon))
        tasks.append(Task { [weak self] in
            for await count in ObservationStream({ [weak self] in self?.currentUnreadCount() ?? 0 }) {
                self?.updateDockBadge(count)
                self?.dropReadChiefPetNotices()
            }
        })
        // The Dock drops the badge while cmux runs windowless with no Dock icon; it comes back with the icon.
        tasks.append(Task { [dockBadge] in await dockBadge.follow(DockBadge.activationPolicies()) })
    }

    /// Follows `notifications.*` as applied: each loaded snapshot and a Settings preview (a Volume drag, #66101).
    func follow(_ settings: SettingsController) {
        tasks.append(Task { [weak self] in
            for await prefs in ObservationStream({ settings.applied.notifications }) {
                guard let self else { return }
                if self.preferences != prefs { self.preferences = prefs }
                self.updateDockBadge(self.currentUnreadCount())
            }
        })
        followChiefPet(settings)
    }

    /// The source of `tab`'s retained marker, from the daemon
    /// (`notification-source-v1`).
    func source(of tab: TabModel) -> NotificationSource {
        NotificationSource(wire: tab.notification?.source)
    }

    // MARK: Interactions

    /// A key reached `window`'s focused terminal or page (not an app shortcut).
    func noteTyping(in window: NSWindow?) {
        guard let tab = focusedTab(in: window) else { return }
        let machine = content(of: window)?.daemon.machineID ?? services?.machines.local.machineID ?? "local"
        recordTyping(tabID: tab, onMachine: machine)
        // Workspace Mark as Unread is this Mac's: typing in another machine's terminal clears none
        // (its tab may share an id with one here).
        if isTerminalFocused(in: window), content(of: window)?.daemon.isLocal != false { clearUnreadMark(ofTab: tab) }
        interacted(.keystroke, tabID: tab, in: window)
    }

    /// Quiet After Typing belongs to the actual tab's machine, including cloned tab ids.
    func recordTyping(tabID: String, onMachine machine: String, at instant: ContinuousClock.Instant = .now) {
        lastKeystroke[TypingTarget(machine: machine, tab: tabID)] = instant
    }

    func typedAgo(tabID: String, onMachine machine: String) -> Double? {
        lastKeystroke[TypingTarget(machine: machine, tab: tabID)].map { Self.seconds(ContinuousClock.now - $0) }
    }

    /// A mouse-down landed in `window` at `location` (window coordinates,
    /// after AppKit dispatched it): reads the pane under the pointer, never
    /// another one, so a ring stays until its own pane is clicked. A click
    /// outside the panes (sidebar, titlebar, tab bar gaps) reads nothing. A
    /// left press on a pane's tab strip waits for its mouse-up (``noteMouseUp(in:at:)``):
    /// it may start dragging the tab or the pane, and the ring goes with it. A ring the click reads blinks out at once (cmux#46908).
    /// `screen`: where it went down before dispatch (a titlebar press may have moved the window
    /// since); `synthetic`: the app's own input (`SyntheticInput`), whose button is no hardware's.
    func noteMouseDown(in window: NSWindow?, at location: NSPoint, left: Bool = true,
                       screen: NSPoint? = nil, synthetic: Bool = false) {
        // A right or middle press during a strip drag leaves the drag alone.
        if !left, stripPress != nil, leftButtonIsDown() { return }
        // Any new press ends the holds of earlier moves: the person has moved on.
        stripPress = nil
        endViewHolds()
        guard let press = clickedTab(in: window, at: location) else { return }
        if left, press.onStrip, let window {
            beginStripPress(tab: press.tab, target: interactionTarget(tabID: press.tab, in: window), at: screen ?? window.convertPoint(toScreen: location), synthetic: synthetic, pane: press.pane, in: content(of: window))
            return
        }
        if let pane = press.pane, content(of: window)?.layoutModel.enterAttention(pane, click: true) == true { return }
        interacted(.click, tabID: press.tab, in: window)
    }

    /// The selected tab of the pane under `location` in `window`. A child
    /// window (a Chromium page's) is hit-tested in the workspace window it
    /// belongs to. A window outside any workspace window, or one showing a top
    /// page, reads the tab that has the keyboard, which the click gave it.
    /// `onStrip`: the press is on the pane's tab strip, found from the pane's own
    /// strip rather than a window hit test (in the top row the titlebar takes that).
    func clickedTab(in window: NSWindow?, at location: NSPoint) -> (tab: String, onStrip: Bool, pane: LayoutPaneID?)? {
        guard let services, let window else { return nil }
        let host = CmuxApplication.accessibilityWindow(for: window) ?? window
        guard let controller = services.windows.controllers.first(where: { $0.window === host }),
              controller.state.page == nil, let content = controller.content else { return focusedTab(in: window).map { ($0, false, nil) } }
        let inHost = host === window ? location : host.convertPoint(fromScreen: window.convertPoint(toScreen: location))
        let root = content.layoutView
        let point = root.convert(inHost, from: nil)
        let hits = content.layoutModel.visiblePanes.filter { root.frame(of: $0)?.contains(point) == true }
        // Overlapping panes (a docked column over the strip): the click focused the front one. A
        // click there that moved no focus reads nothing rather than a guess.
        let focused = controller.focus.state.pane
        guard let pane = hits.first(where: { $0.rawValue == focused }) ?? (hits.count == 1 ? hits.first : nil),
              let model = content.paneModel(key: pane.rawValue), !model.tabs.isEmpty else { return nil }
        // The tab the strip shows, which its ring is drawn for (``shownTab(of:)``).
        let shown = content.panes[pane]?.stripModel.selectedID?.rawValue ?? controller.state.selection.selection(in: model.id)
        let tab = (model.tabs.first { $0.id == shown } ?? model.tabs[min(max(model.defaultTabIndex, 0), model.tabs.count - 1)]).id
        let strip = content.panes[pane]?.view.stripView
        let onStrip = strip.map { $0.window === host && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.contains($0.convert(inHost, from: nil)) } ?? false
        return (tab, onStrip, pane)
    }

    /// A window's settled focus or key holder changed: the viewed-tab rules read it (one path for a focus and for an
    /// unread mark that lands on a viewed tab); a tab is viewed while its window holds the keys and cmux is active.
    func focusDidSettle(_ state: FocusState, in controller: WindowController) {
        viewedRevision &+= 1
    }

    /// Opens the tab of `surface` (banner click) and reads it per policy.
    func open(surface: SurfaceID?, banner: String? = nil) {
        guard let services, let surface, let store = store(ofBanner: banner) else { return } // a launch click can land before its tab loads: wait up to 15 s
        desktop.whenFound(limit: .seconds(15), find: { [weak self] in _ = store.tabListRevision; return self?.locate(surface: surface, in: store) }, missed: { [weak self] in self?.note("open: surface \(surface.rawValue) not found after 15 s") }) { [weak self] located in
            AppActionContext(services: services).reveal(located, front: true); services.agentTabs.existingView(located.tab.id)?.focusAsk(); self?.interacted(.open, tab: located.tab)
        }
    }

    /// A reply banner's text (`notify --reply`) for the terminal of `surface`:
    /// pasted, then Return as its own key, as the old app sent it (a full-screen
    /// agent editor reads a pasted newline as a line break, not a submit). The
    /// reply answered the notification, so its tab is read.
    /// Only while the banner's notification is still the tab's unread one: a
    /// banner left in Notification Center from an earlier launch, or one a newer
    /// notification replaced, must not type into whatever runs there now.
    func reply(banner: String, surface: SurfaceID?, text: String) {
        guard let services, let surface, !text.isEmpty, let located = locate(surface: surface, in: services.daemon.store),
              located.tab.kind == .pty, let marker = located.tab.notification, marker.unread,
              banner == bannerID(of: marker.notification) else {
            note("reply refused: \(banner) is not the tab's unread notification")
            return
        }
        type(text, into: located)
    }

    /// A banner's Mark as Read: reads the tab of `surface` in place (no window, no focus change),
    /// as a dismiss verb does.
    func markRead(banner: String, surface: SurfaceID?, in store: DaemonStore) {
        guard let surface, let located = locate(surface: surface, in: store) else {
            note("mark read: \(banner) has no tab")
            return
        }
        note("mark read \(banner) \(located.tab.id)")
        ProgramStatusSeenStore.shared.markSeen(located.tab)
        acknowledge(located.tab)
    }

    /// Opening from a verb (jump to unread): reads it unless the policy is `never`.
    func opened(_ tab: TabModel) {
        interacted(.open, tab: tab)
    }

    func interacted(_ trigger: NotificationTrigger, tabID: String) {
        guard let services, let tab = Self.tab(id: tabID, in: services.daemon.store) else { return }
        interacted(trigger, tab: tab)
    }

    func interactionTarget(tabID: String, in window: NSWindow?) -> TabInteractionTarget? {
        guard let services else { return nil }
        let content = content(of: window)
        let daemon = content?.daemon ?? services.daemon
        guard let tab = daemon.store.tab(idOrResource: tabID) else { return nil }
        // Typing reaches this on every keystroke; use the store's identity indexes to check
        // ownership without allocating and walking the workspace's entire tab tree.
        if let content {
            guard let pane = daemon.store.pane(holding: tab),
                  daemon.store.workspace(containing: pane.handle) === content.workspace else { return nil }
        }
        return TabInteractionTarget(tab: tab, store: daemon.store, local: daemon.isLocal)
    }

    /// The daemon whose store holds `tab`, by identity (a forked machine reuses ids); nil: no services.
    func owner(of tab: TabModel) -> DaemonService? { services?.machines.daemon(forTab: tab) }

    func interacted(_ trigger: NotificationTrigger, target: TabInteractionTarget) {
        guard target.isCurrent else { return } // a closed tab or replaced store, or a newer request
        interacted(trigger, tab: target.tab, owner: services?.machines.daemons.first { $0.store === target.store })
    }

    func interacted(_ trigger: NotificationTrigger, tabID: String, in window: NSWindow?) {
        guard let target = interactionTarget(tabID: tabID, in: window) else { return }
        interacted(trigger, target: target)
    }

    /// The workspace content `window` shows (a Chromium page window resolves to its cmux window);
    /// nil for a window that shows none.
    private func content(of window: NSWindow?) -> WorkspaceContentController? {
        guard let host = window.map({ CmuxApplication.accessibilityWindow(for: $0) ?? $0 }) else { return nil }
        return services?.windows.controllers.first(where: { $0.window === host })?.content
    }

    /// Resolve `tabID` within the shown workspace. Return false when that workspace has no tab by
    /// that id so callers can apply the local fallback only on a local workspace.
    @discardableResult
    func interacted(_ trigger: NotificationTrigger, tabID: String, in workspace: WorkspaceModel, local: Bool) -> Bool {
        let tabs = workspace.screens.lazy.flatMap(\.panes).flatMap(\.tabs)
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return false }
        interacted(trigger, tab: tab)
        return true
    }

    /// One read rule on every machine: the policy decides and `owner`, the tab's daemon, is told
    /// (a remote tab once only hid its attention ring, so its notification rang on).
    func interacted(_ trigger: NotificationTrigger, tab: TabModel, owner known: DaemonService? = nil) {
        let owner = known ?? self.owner(of: tab), local = owner?.isLocal ?? true
        // Going into a tab a strip press held ends the hold: its focus is a look again.
        if [.click, .keystroke, .open].contains(trigger), !viewHolds.isEmpty { viewHolds.remove(tab.id) }
        // Any look sees OSC 7501 done/error, a chat's done turn, its row's symbols (view state; owners keep facts).
        ProgramStatusSeenStore.shared.markSeen(tab)
        if [.focus, .click, .open].contains(trigger), let store = (owner ?? services?.daemon)?.store { StatusMapping.shared.markSeen(workspaceOf: tab, in: store) }
        if local, agentFinished[tab.id] != nil, NotificationPolicy(prefs: preferences).clears(trigger, for: .agent) {
            note("\(trigger.rawValue) read agent turn \(tab.id)")
            agentFinished[tab.id] = nil
            quietAgentFinishes.remove(tab.id)
            if DesignSettings.shared.attention.flashesOnEntry(trigger) { entryReads.insert(tab.id) }
        }
        readMark(trigger, tab: tab, owner: owner)
        guard tab.hasUnread else { return }
        guard NotificationPolicy(prefs: preferences).clears(trigger, for: source(of: tab)), trigger != .keystroke || tab.keyMayRead() else { return }
        if let owner, !local, !owner.supports(DaemonCapability.notificationAck.rawValue) {
            return note("\(trigger.rawValue) cannot read \(tab.id) on \(owner.machineID): no notification-ack-v1")
        }
        note("\(trigger.rawValue) read \(tab.id)")
        if DesignSettings.shared.attention.flashesOnEntry(trigger) { entryReads.insert(tab.id) }
        acknowledge(tab, owner: owner)
    }

    /// The person went into a tab an agent marked (a click, a key, opening it, or focus under the `focus` dismissal): its ring has done its job,
    /// the mark stays until the agent clears it or the page changes.
    func dismissAttention(_ trigger: NotificationTrigger, tab: TabModel) {
        // Hiding the ring is this client's view state, so a mark without a request id (an older
        // daemon's) hides it too, by its generation; only the owner's clear needs the id.
        // Opening it (jump to unread, a banner) goes into the tab as a click does.
        guard tab.attention != nil, [.click, .keystroke, .open].contains(trigger) || trigger == .focus && NotificationPolicy(prefs: preferences).clears(.focus, for: .agent) else { return }
        hideAttentionRing(of: tab)
    }

    /// Going into a pane (a click or a key) reads its tab's Mark as Unread, as it reads an unread
    /// notification: the ring both draw goes with it. Focus alone keeps the mark (a tab marked
    /// while viewed stays marked until it is viewed again, ``clearTabMarks(entering:)``).
    private func readMark(_ trigger: NotificationTrigger, tab: TabModel, owner: DaemonService?) {
        dismissAttention(trigger, tab: tab)
        guard tab.markedUnread, trigger == .click || trigger == .keystroke && tab.keyMayRead(), let daemon = owner ?? services?.daemon else { return }
        note("\(trigger.rawValue) read mark \(tab.id)")
        if DesignSettings.shared.attention.flashesOnEntry(trigger) { entryReads.insert(tab.id) }
        try? TabUnreadMark.set(false, tab: tab, daemon: daemon)
    }

    /// Typing into a terminal clears its workspace's manual unread mark, as
    /// terminal input did in the old app; focus, selection, and typing in
    /// a page or find bar keep it.
    private func clearUnreadMark(ofTab tab: String) {
        // Runs per keystroke: no workspace or tab walk unless some workspace is marked (a kept count).
        guard let services, services.daemon.store.unreadTotals.markedWorkspaces > 0,
              let workspace = WorkspaceUnreadMark.workspace(ofTab: tab, in: services.daemon.store),
              workspace.markedUnread else { return }
        // One clear per echo window, however fast the keys come.
        WorkspaceUnreadMark.set(false, on: [workspace], daemon: services.daemon, throttled: true)
    }

    /// Acknowledges `tab` in its daemon (a dismiss verb, or a policy trigger). On another machine only
    /// the daemon is told: banners, feed, approvals and pet are this Mac's, by ids a fork may share.
    func acknowledge(_ tab: TabModel, owner known: DaemonService? = nil) {
        if frontedArrival == tab.id { frontedArrival = nil } // read on sight: the Mac tab of a Cloud chat takes no mark
        let remote = (known ?? owner(of: tab)).flatMap { $0.isLocal ? nil : $0 }
        note(remote.map { "ack \(tab.id) on \($0.machineID)" } ?? "ack \(tab.id)")
        if remote == nil {
            if agentFinished[tab.id] != nil { agentFinished[tab.id] = nil }
            quietAgentFinishes.remove(tab.id)
            timeouts.removeValue(forKey: tab.id)?.cancel()
            approvals.forget(tab: tab.id, retire: true)
            finishedBursts.read(tab: tab.id)
            chiefPet?.read(tab: tab.id)
            desktop.withdraw(banners.removeValue(forKey: tab.id) ?? [])
            // A Mac tab that shows a Cloud chat keeps that chat's banners under its machine (`arriveFronted`).
            if let machine = frontedMachine(ofMacTab: tab.id) { desktop.withdraw(banners.removeValue(forKey: Self.bannerKey(tab.id, machine: machine)) ?? []) }
        } else if let remote { desktop.withdraw(banners.removeValue(forKey: Self.bannerKey(tab.id, machine: remote.machineID)) ?? []) } // its own banners only
        let driver = remote == nil ? feedDriver : nil
        // Read now (dots, badges, Cmd-Opt-U) and kept while the daemon is down or restoring; the tree's echo settles
        // it, only the daemon's refusal rolls it back (DaemonService+TabReads).
        guard let daemon = remote ?? services?.daemon else { return tab.expectNotificationRead() }
        daemon.readNotification(of: tab) { reply in
            // Items that already moved are read in the cloud (B5).
            // task-owner: one hop to the feed driver per answered read; nothing to cancel
            if let refused = reply.refused, !refused.isEmpty { Task { await driver?.acknowledged(refused) } }
        }
    }

    /// An agent chat's turn ended: with `notifications.attention.agentChats` on (off by default),
    /// ring the panes that show its tab until the person goes in. Off, this records nothing:
    /// acpmux reads a turn that ends in a shown chat at once, as before #22678, and a turn that
    /// ends unseen rings through its unread notification like any tab (cmux#34447). A chat the person is looking at
    /// (the focused content of the key window) never rings, and a burst pulses once: a finish
    /// within `burstWindow` of the last pulse rings at rest (cmuxterm-hq#2959). Only the chat's own tabs are read, from
    /// the store's index by session id: a turn end of any chat on any machine never walks every tab of every workspace
    /// (design audit 2026-11-18 finding 7).
    func agentTurnEnded(session: String) {
        guard let services else { return }
        agentTurnEnded(session: session, in: services.daemon.store)
    }

    func agentTurnEnded(session: String, in store: DaemonStore,
                        rings: Bool = DesignSettings.shared.attention.rings(agentChat: true),
                        viewed: ((String) -> Bool)? = nil, now: ContinuousClock.Instant = .now) {
        guard rings else { return }
        for tab in store.tabs(agentSession: session)
        where tab.agentSession?.session == session && !(viewed?(tab.id) ?? isViewed(tab.id)) {
            agentFinishGeneration &+= 1
            agentFinished[tab.id] = agentFinishGeneration
            if let last = lastAgentPulse, now - last < Self.burstWindow {
                quietAgentFinishes.insert(tab.id)
            } else {
                quietAgentFinishes.remove(tab.id)
                lastAgentPulse = now
            }
            note("agent turn ended \(tab.id)")
        }
    }

    /// Turn ends closer together than this pulse once; the rest ring at rest.
    static let burstWindow: Duration = .milliseconds(900)

    // MARK: Arrival

    private func arrived(_ notification: DaemonNotification, from daemon: DaemonService) { // a banner of another machine's names it (`bannerMachine`)
        let located = notification.surface.flatMap { locate(surface: $0, in: daemon.store) }, machine = daemon.isLocal ? nil : daemon.machineID
        // A Cloud chat this Mac's tab shows in place: its tab on the Cloud machine is in no window, so the Mac tab takes it.
        if let machine, let located, let mac = frontingMacTab(of: located.tab, onMachine: machine) {
            return arriveFronted(notification, mac: mac, machine: machine)
        }
        arrive(notification, located: located, workspace: located == nil ? daemon.store.workspace(namedBy: notification) : nil, machine: machine)
    }

    /// One arrival on `located` (nil: its tab is not in the store). `workspace`: the workspace a
    /// notification with no tab belongs to (`notify --workspace`), else nil. `visibility` is where
    /// the tab is for the user now (`visibility(of:)` when nil); tests pass their own.
    func arrive(_ notification: DaemonNotification, located: LocatedTab?, workspace: WorkspaceModel? = nil,
                visibility: TerminalVisibility? = nil, machine: String? = nil) {
        let source = NotificationSource(wire: notification.source)
        if source == .terminal, !terminalNotificationsEnabled() {
            note("arrived \(notification.notification.rawValue) terminal off (desktop-notifications = false)")
            if let located { acknowledge(located.tab) }
            return recordDelivery(notification, machine: machine, suppressed: .desktopNever)
        }
        var arrival = NotificationPolicy.Arrival(source: source)
        arrival.bannerAllowed = notification.desktop
        arrival.appActive = services?.appActiveSource() ?? false
        let keys = (located?.workspace ?? workspace).map { notificationKeys(of: $0) }
        arrival.workspaceMuted = keys?.muted ?? false
        (arrival.soundEvent, arrival.soundScope) = soundGate.classify(level: notification.level.rawValue, source: source,
                                                                     agent: located?.tab.agentSession?.harness ?? located?.tab.agent?.agent, workspace: keys?.soundRule)
        if let located {
            arrival.paneIsViewed = isViewed(located.tab.id)
            arrival.typedAgo = typedAgo(tabID: located.tab.id, onMachine: machine ?? services?.machines.local.machineID ?? "local")
        }
        let components = Calendar.current.dateComponents([.hour, .minute], from: Date())
        arrival.minuteOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        var decision = NotificationPolicy(prefs: preferences).decide(arrival)
        let suppressed = NotificationPolicy(prefs: preferences).suppression(of: arrival, decision: decision)
        note("arrived \(notification.notification.rawValue) \(source.rawValue) tab=\(located?.tab.id ?? "-") \(decision)")
        guard let located else {
            guard desktopPostingEnabled else { return note("desktop posting suppressed") }
            feedDriver?.run()
            if let workspace, decision.attention { moveToTop(workspace, finishedTurn: notification.isFinishedTurn) }
            soundGate.admit(&decision, cooldownSeconds: preferences.sounds.cooldownSeconds)
            if decision.desktop {
                // A workspace's notification names its workspace in the title, as a terminal's does.
                post(notification, tab: nil, workspace: workspace?.id, workspaceName: workspace?.displayName,
                     sound: decision.sound, volume: decision.soundVolume, machine: machine)
            }
            recordDelivery(notification, machine: machine, suppressed: suppressed, incognito: workspace.map { services?.windows.isIncognito(workspace: $0.id) == true } ?? false)
            if !notification.desktop, let sound = decision.sound { soundGate.player.play(sound, volume: decision.soundVolume, banner: false) }
            if let mode = decision.bounce { dockAttention.bounce(untilActive: mode == .untilActive) }
            return
        }
        if decision.acknowledge {
            // Read on sight: under `sounds.when = always` it still sounds (no banner shows for it).
            soundGate.playSeen(decision, sounds: preferences.sounds)
            acknowledge(located.tab)
            return recordDelivery(notification, machine: machine, suppressed: suppressed ?? .viewed)
        }
        // A turn that finished in front of the user posts no banner (cx-slk1h); it is read at once only in the pane they
        // are in (`isWatched`) under `focus`. One only on screen (a split, Home's terminals beside its chat) keeps its dot
        // and ring until gone into (cmux#66250), as does any under `click`. An ask or error, or an earlier one the tab
        // still holds, stays unread even there (acknowledging reads the whole tab).
        let shown = visibility ?? self.visibility(of: located)
        if notification.isFinishedTurn, shown.isVisible, !located.tab.holdsUnreadAsk(besides: notification) {
            recordDelivery(notification, machine: machine, suppressed: .viewed)
            guard shown.isWatched, NotificationPolicy(prefs: preferences).clears(.focus, for: source) else {
                // Seen finishing, so no banner; the ring waits for the person to go into the pane.
                return keepSeenUnread(located, decision: decision, note: "finished turn visible: kept unread, no banner")
            }
            note("finished turn visible: read at once")
            soundGate.playSeen(decision, sounds: preferences.sounds)
            acknowledge(located.tab)
            return
        }
        let program = programStatus(of: notification, source: source, located: located)
        if program == nil, source == .terminal,
           ProgramStatusNotification.looksLikeAlert(title: notification.title, level: notification.level) {
            holdUntilRecord(notification, located: located) { [weak self] found in
                self?.deliver(notification, source: source, located: located, decision: decision, program: found, suppressed: suppressed, machine: machine)
            }
            return
        }
        deliver(notification, source: source, located: located, decision: decision, program: program, visibility: shown, suppressed: suppressed, machine: machine)
    }

    /// An arrival the user saw land, kept unread for a click in its pane: it posts nothing, the
    /// feed hears it did not alert here (so it is not mirrored to the iPhone), and the timeout
    /// dismissal still gets its deadline.
    private func keepSeenUnread(_ located: LocatedTab, decision: NotificationPolicy.Decision, note line: String) {
        note(line)
        soundGate.playSeen(decision, sounds: preferences.sounds)
        feedDriver?.noteArrival(terminal: located.tab.terminalResourceID?.rawValue, alerted: false)
        if let seconds = decision.timeout { scheduleTimeout(seconds, tabID: located.tab.id) }
    }

    /// The rest of an arrival once its OSC 7501 record (if any) is known.
    func deliver(_ notification: DaemonNotification, source: NotificationSource, located: LocatedTab,
                 decision held: NotificationPolicy.Decision, program: ProgramStatusNotification?,
                 visibility: TerminalVisibility? = nil, suppressed: NotificationDeliveryReason? = nil, machine: String? = nil) {
        var decision = held
        // An OSC 7501 done for a terminal the user can see posts nothing (cx-kxa2); read at once only in the pane they
        // are in under `focus`, else it keeps its ring until gone into (cmux#66250).
        if let program, case let shown = visibility ?? self.visibility(of: located), !program.notifies(visibility: shown) {
            recordDelivery(notification, machine: machine, suppressed: .viewed)
            guard shown.isWatched, NotificationPolicy(prefs: preferences).clears(.focus, for: source) else {
                return keepSeenUnread(located, decision: decision, note: "program status \(program.reason.rawValue) visible: kept unread, no banner")
            }
            note("program status \(program.reason.rawValue) visible: read at once")
            soundGate.playSeen(decision, sounds: preferences.sounds)
            acknowledge(located.tab)
            return
        }
        // The feed (and the iPhone push) gets only what would alert on this Mac: the
        // driver's pass applies the policy to the daemon's item, and a notice that did
        // not alert here (pane in view, app active, banners off) stays local.
        moveToTop(located.workspace, finishedTurn: notification.isFinishedTurn)
        notifyChiefPet(notification, located: located, decision: decision, program: program)
        // Showcase captures read and order rows as the app does, and post nothing.
        guard desktopPostingEnabled else {
            note("desktop posting suppressed")
            if let seconds = decision.timeout { scheduleTimeout(seconds, tabID: located.tab.id) }
            return
        }
        feedDriver?.noteArrival(terminal: located.tab.terminalResourceID?.rawValue, alerted: decision.alerts); services?.windows.active?.prewarm.attention(located.tab.id) // its click is likely next: attach ahead (none with a surface)
        feedDriver?.run()
        soundGate.admit(&decision, cooldownSeconds: preferences.sounds.cooldownSeconds)
        if decision.desktop {
            // Agents finishing together in one workspace share one silent digest banner (FinishedBannerBursts).
            let digest = program == nil ? finishedBursts.join(notification, banner: bannerID(of: notification.notification, machine: machine), workspace: located.workspace.id, tab: located.tab.id, clock: clock) : nil
            desktop.withdraw(digest?.replacing ?? [])
            // A digest names only its workspace: its agents sit in several tabs.
            post(notification, tab: digest == nil ? located.tab : nil, workspace: located.workspace.id,
                 workspaceName: located.workspace.displayName, sound: digest == nil ? decision.sound : nil, volume: decision.soundVolume,
                 program: program, headline: digest.map { String(localized: "notifications.finishedBurst.title", defaultValue: "\($0.count) agents finished",
                                                                       table: "NotificationsPanel", bundle: .module.inAppLanguage) },
                 owner: located.tab, machine: machine)
            recordDelivery(notification, machine: machine, suppressed: nil, digest: digest != nil,
                           incognito: services?.windows.isIncognito(workspace: located.workspace.id) == true)
        } else {
            recordDelivery(notification, machine: machine, suppressed: suppressed ?? .desktopNever)
        }
        if !decision.desktop, let sound = decision.sound { soundGate.player.play(sound, volume: decision.soundVolume, banner: notification.desktop) }
        if let kind = desktop.announce(notification, decision: decision, appActive: services?.appActiveSource() ?? false, paneIsViewed: isViewed(located.tab.id),
                                       name: services?.windows.isIncognito(workspace: located.workspace.id) == true ? nil : shownName(of: located.tab)) { note("announced \(kind) tab=\(located.tab.id)") }
        if let seconds = decision.timeout { scheduleTimeout(seconds, tabID: located.tab.id) }
        if let mode = decision.bounce { dockAttention.bounce(untilActive: mode == .untilActive) }
    }

    /// Posts `notification`'s banner. `tab` is the tab the banner names (nil: a digest, or no
    /// tab in the store); `owner` (default `tab`) is the tab whose read withdraws it. The title is
    /// where it came from (`workspaceName › tab`), which the app writes, so a terminal program
    /// cannot pose as another terminal; the poster's title is the subtitle.
    private func post(_ notification: DaemonNotification, tab: TabModel?, workspace: String?, workspaceName: String? = nil,
                      sound: String?, volume: Double = 1, program: ProgramStatusNotification? = nil, headline: String? = nil,
                      owner: TabModel? = nil, machine: String? = nil) {
        let id = bannerID(of: notification.notification, machine: machine) // ids are each daemon's
        let owner = owner ?? tab
        // An OSC 7501 alert reads in the app's language; the daemon's English is the fallback.
        let headline = headline ?? program?.title(localizations: localizations) ?? notification.title
        let incognito = workspace.map { services?.windows.isIncognito(workspace: $0) == true } ?? false // A permission prompt's answers and body; none in an incognito window, decided at arrival.
        withApproval(of: notification, tab: owner) { [weak self] asked in
            guard let self else { return }; let approval = incognito ? nil : asked
            let content = self.bannerFormatter.content(
                headline: headline, posterSubtitle: notification.shownSubtitle,
                body: approval?.summary ?? notification.bannerBody(previews: self.previews, screenLocked: self.screenLocked()),
                workspace: workspaceName, tab: tab.map { self.shownName(of: $0) }, host: tab?.remote?.sessionName, plain: approval == nil)
            self.desktop.post(id: id, title: content.title, subtitle: content.subtitle, body: content.body,
                              surface: notification.surface?.rawValue, workspace: workspace, defaultSound: sound == "default",
                              attachment: program.flatMap { StatusNotificationImage.data($0.reason) },
                              reply: notification.reply && owner?.kind == .pty, approval: approval != nil, alwaysAllow: approval?.alwaysOffered == true, incognito: incognito)
            if let sound, sound != "default" { self.soundGate.player.play(sound, volume: volume, banner: true) }
            if let owner {
                self.banners[Self.bannerKey(owner.id, machine: machine), default: []].append(id)
                self.approvals.keep(id, approval: approval, tab: owner.id)
            }
        }
    }

    /// The name a banner or the Chief pet gives `tab`: a Home conversation tab its conversation's
    /// (a Chief's own name, as its tab strip shows it), any other tab its record's.
    func shownName(of tab: TabModel) -> String {
        guard tab.kind == .conversation, let home = services?.home else { return tab.displayTitle }
        return home.tabTitle(for: tab)
    }

    private func scheduleTimeout(_ seconds: Double, tabID: String) {
        note("timeout \(tabID) in \(seconds)s")
        let timer = timeouts[tabID] ?? DemandTimer(owner: "notifications.timeout", clock: clock)
        timeouts[tabID] = timer
        timer.schedule(after: .seconds(seconds)) { @MainActor [weak self] in
            self?.timeouts[tabID] = nil
            self?.interacted(.timeout, tabID: tabID)
        }
    }

    /// Tells the daemon what became of `notification`'s banner (`record-notification-delivery`), fire-and-forget off
    /// the main actor; an older daemon without `notification-ack-v1` refuses it and `send` logs that. `machine`: the
    /// machine whose daemon posted it (nil: this Mac's), which alone knows its id.
    func recordDelivery(_ notification: DaemonNotification, machine: String? = nil, suppressed: NotificationDeliveryReason?, digest: Bool = false, incognito: Bool = false) {
        let receipt = NotificationDeliveryReceipt(suppressed: suppressed, digest: digest, incognito: incognito, permissionDenied: desktop.authorization == "denied")
        let id = notification.notification
        let daemon = machine.map { services?.machines.daemon(machine: $0) } ?? services?.daemon
        daemon?.send("record-notification-delivery") { try await $0.recordNotificationDelivery(id, desktop: receipt.desktop, reason: receipt.reason?.rawValue) }
    }

    func note(_ line: String) {
        FileHandle.standardError.write(Data("notification note: \(line)\n".utf8)); log.append(line); if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) } // stderr: the probes read the app's output log
    }
}

/// The app's half of the Needs you banners (``AttentionBanners``): its machines, windows and marked-tab list.
extension NotificationCenterService: AttentionBannerHost {
    var attentionTabs: AgentPaneAttentionTabs? { services?.attentionTabs }
    var attentionDaemons: [DaemonService] { services?.machines.daemons ?? [] }
    func isIncognito(_ workspace: WorkspaceModel) -> Bool { services?.windows.isIncognito(workspace: workspace) == true }

    /// Tab `tabID` of machine `machine` is the focused content of the key window while cmux is
    /// active (``isViewed(_:)`` on that machine only).
    func isViewed(_ tabID: String, onMachine machine: String) -> Bool {
        guard let services, NSApp.isActive else { return false }
        return services.windows.controllers.contains { ownsKey($0) && viewedTab($0) == tabID && $0.content?.daemon.machineID == machine }
    }
}
