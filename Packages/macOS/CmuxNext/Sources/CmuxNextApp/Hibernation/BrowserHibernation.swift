import AppKit
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDesign
import CmuxNextHibernation
import CmuxNextSettings
import CmuxNextWakeups
import Observation
import os

/// Hibernates hidden browser pages and restores them when shown
/// (plans/cmux-next/tab-lifecycle.md). Configured by
/// `browser.hibernation`; "off" disables it completely.
///
/// A page never reloads unless the person asks (Leo, 2026-10-26: "why does cmux-next's browser
/// keep refreshing and reloading?"). A discarded page reloads when it wakes, so by default hidden
/// pages only freeze (they keep their memory and state) and nothing is discarded on its own; the
/// timeout and memory pressure discard only once cmux.json sets `browser.hibernation`
/// (`BrowserHibernationSetting.discardsAutomatically`). Every discard and every restore is logged
/// at notice level with its cause, so a reload in the field can be traced.
///
/// Triggers are events only: a page hides (a one-shot deadline for the
/// earliest page to reach its threshold), the memory pressure dispatch
/// source, a settings change, or the user's Hibernate Tab action. There is
/// no polling. Before a page hibernates, a probe asks it for playing media
/// and edited form fields (with a deadline) and captures its history; the
/// hibernate event is sent only while the page is still hidden with the
/// same generation, so a page the user selects meanwhile is never touched.
///
/// Long before that, a hidden Chromium or WebKit page freezes after
/// `browser.freezeHiddenTabs` seconds (30 by default) to save power, and
/// thaws when it shows, when an agent drives it, or before it hibernates.
///
/// The tabs beside each pane's shown tab (`browser.keepNeighborTabsAwake`,
/// one on each side by default) never freeze or hibernate, and wake as soon
/// as they become neighbors, so Ctrl-Tab, Cmd-Shift-[ ] and the next click
/// show a live page. A hovered tab wakes too. Memory pressure and Low Power
/// Mode turn this off (plans/cmux-next/neighbor-tabs-DESIGN.md).
///
/// Which page goes first is a ranking (`HibernationPlanner.idleness`): how long it has been
/// hidden, how often the person showed it in the last hour, and under memory pressure how much
/// memory it holds. A few pages go per pass (`HibernationPlanner.Pace`), never all at once.
/// A page never hibernates while it shows, plays (an element or Web Audio), captures, has DevTools
/// open, an agent holds its lease or called it lately, a download it started runs, it holds the
/// person's form input (also in a child frame it cannot read), its `beforeunload` would ask, or it
/// has a connected WebRTC peer or an open device; the
/// page's own answers keep it at every memory pressure (`PageProbe`). Pinned tabs and Never
/// Hibernate hosts stay unless the setting says otherwise.
@MainActor
final class BrowserHibernation {
    private(set) weak var cache: TabContentCache?
    var history = BrowserHibernationHistory()
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hibernation")
    private(set) var setting: BrowserHibernationSetting = .fallback
    private(set) var pressure: MemoryPressureLevel = .normal
    /// Seconds after an agent's call during which its hidden page stays awake
    /// whatever the memory pressure, so a page does not close under a script
    /// or between two calls of one task.
    static let agentGrace: Double = 30
    /// History and snapshot captured by the probe, and why the page goes, used by the `release` effect.
    var prepared: [String: (state: BrowserRestoreState, snapshot: HibernationSnapshots.Picture?, cause: String)] = [:]
    /// Hibernated pages' pictures (`HibernationSnapshots`), and their wakes (`debug.surfaces`).
    let snapshots = HibernationSnapshots()
    var wakeLog = HibernationWakes()
    /// A navigation that woke a hibernated page, applied once it is back; at most one per page.
    var pendingWakes: [String: HibernatedBrowserTab.Wake] = [:]
    /// Pages a discard probe is asking now.
    var probing: Set<String> = []
    /// Pages the person discarded (Hibernate Tab): only a show or a wake restores them, never a
    /// neighbor or hover prewarm.
    var discardedByUser: Set<String> = []
    /// Why a prewarm restores a page (`neighbor`, `hover`), read by the restore's log.
    var prewarmCauses: [String: String] = [:]
    /// Hidden pages whose `beforeunload` asked, once, right before a discard: they stay until shown,
    /// and their handlers do not run again on every replan (each run is the page's own unload logic
    /// on a page that lives on).
    var askedBeforeUnload: Set<String> = []
    let deadline = DemandTimer(owner: "BrowserHibernation")
    /// Hidden pages frozen now (`browser.freezeHiddenTabs`); they thaw when shown or driven.
    var frozen: Set<String> = []
    /// Pages a freeze probe is asking (media, Web Audio, capture).
    var freezeProbing: Set<String> = []
    let freezeDeadline = DemandTimer(owner: "BrowserFreeze")
    /// The memory pressure events it follows, made by `AppServices` (tests pass their own).
    private let memoryPressure: MemoryPressureEvents
    private var pressureObservation: MainActorHandlerRegistration<MemoryPressureLevel>?
    /// Pinned state of a tab (the daemon record); injected by the App.
    var isPinned: (String) -> Bool = { _ in false }
    /// Memory pressure changed (the App resizes the terminal warm set).
    var onPressureChange: ((MemoryPressureLevel) -> Void)?
    var exemptions: [String: HibernationPlanner.Exemption] = [:]
    private var settingsObservation: Task<Void, Never>?
    var hibernatedCount = 0
    /// Hidden agent chat pages, on the same setting and pressure.
    var agentPages: AgentPageHibernation? {
        didSet { agentPages?.update(setting: setting, pressure: pressure) }
    }
    var restoredCount = 0
    /// Each pane's tab order and shown tab, from its `PaneController`.
    var neighbors = NeighborTabs()
    /// Tabs kept awake now because they sit beside a shown tab.
    var awakeNeighbors: Set<String> = []
    /// Pages a hover restored from hibernation: when their grace ends still hidden, or a newer hover
    /// needs their room, they are discarded again.
    var hoverRestores = HoverRestores()
    /// The tabs a workspace row's click would show in a window (`WindowController.shownTabsIfSelected`); injected by the App.
    var workspaceTabs: (_ workspace: String, _ window: String) -> [String] = { _, _ in [] }
    /// Seconds a hovered tab stays awake after the hover, as for an agent's call.
    static let hoverGrace: Double = 30
    /// Pages woken early (neighbors and hovers): `debug.surfaces` and the bench read it.
    var prewarmedCount = 0
    /// The clock hidden, grace and backoff times are read from (tests set it, as for
    /// `AgentPageHibernation.now`). The probe's own deadlines stay on the wall clock.
    var now: () -> ContinuousClock.Instant = { .now }
    /// How long a hidden page has to answer the probe or say whether its `beforeunload` asks
    /// (a seam: tests that do not check a silent page set it longer, so a starved test machine is not
    /// a page that did not answer).
    var pageDeadline: Duration = .seconds(2)
    let lowPower: LowPowerMode
    private var lowPowerObservation: LowPowerModeObservation?
    /// The page's freeze control (a seam for tests; Chromium and WebKit pages in the app).
    var freezer: (any BrowserTab) -> (any BrowserFreezing)? = { $0 as? any BrowserFreezing }

    /// Tabs whose browser lease an agent holds now (`noteLease`).
    private(set) var leased: Set<String> = []
    /// Hidden pages whose workspace hibernates (`hibernateForWorkspace`): discarded without
    /// `browser.hibernation`, still after every page check; cleared when shown or closed.
    var workspaceDue: Set<String> = []
    /// A download tab `key` started still runs; injected by the App.
    var isDownloading: (String) -> Bool = { _ in false }
    /// Samples each browser tab's memory (renderer footprint, shared renderers split); injected
    /// by the App. Run only under memory pressure, at most every `memoryMaxAge` seconds.
    var measureMemory: (() async -> [String: UInt64])?
    private(set) var memoryBytes: [String: UInt64] = [:]
    private var memoryMeasuredAt: ContinuousClock.Instant?
    private var measuringMemory = false
    static let memoryMaxAge: Double = 30
    static let keptBackoff: Double = 60

    /// How long the pointer stays on a tab or row before its pages wake (tests give the gates a `ManualClock`).
    static let hoverDwellDelay: Duration = HoverWakeIntent.dwell
    lazy var tabHover = HoverWakeGate(owner: "BrowserHoverTab") { [weak self] in self?.hoverIntent($0) }
    lazy var workspaceHover = HoverWakeGate(owner: "BrowserHoverWorkspace") { [weak self] in self?.hoverIntent($0) }

    /// Shows of a page that was still frozen (it thawed on the switch): the cold
    /// switches neighbors exist to avoid (`debug.surfaces`, the bench).
    private(set) var coldShows = 0

    /// How workspace hibernation's page discards ended, by outcome (`debug.surfaces`
    /// `workspace_pages`): a page that stayed says why.
    var workspacePageOutcomes: [String: Int] = [:]

    /// Takes a hidden page's picture (a seam for tests): a thumbnail, so none from Chromium (P0 #1; `snapshot` then uses the leave picture).
    var capture: (any BrowserTab) async -> CGImage? = { tab in
        try? await ControlDeadline.shared.run(method: "hibernation.snapshot", deadline: .now + .seconds(2)) { @MainActor in
            try await tab.thumbnail()
        }
    }

    init(cache: TabContentCache, memoryPressure: MemoryPressureEvents, lowPower: LowPowerMode = .system) {
        self.cache = cache
        self.lowPower = lowPower
        self.memoryPressure = memoryPressure
    }

    /// Tabs on each side of a shown tab that stay awake now: the setting, or 0
    /// under memory pressure or in Low Power Mode.
    var neighborRadius: Int {
        NeighborTabs.radius(setting: setting.neighborRadius, pressure: pressure, lowPower: lowPower.isEnabled)
    }

    /// Reads the memory pressure level now (the kernel sends no event for the level the app starts under), then
    /// follows each change (`memoryPressure`; event-driven, no polling). Each level arrives on the main actor and
    /// `stop()` cancels the registration at once, so none lands after `stop()`.
    func start() {
        guard pressureObservation == nil else { return }
        pressureObservation = memoryPressure.observe { [weak self] pressure in self?.pressureDidChange(pressure) }
        memoryPressure.refresh()
        lowPowerObservation = lowPower.observe { [weak self] _ in self?.refreshNeighbors() }
    }

    func stop() {
        agentPages?.pages.stop()
        settingsObservation?.cancel()
        pressureObservation?.cancel()
        pressureObservation = nil
        lowPowerObservation?.cancel()
        lowPowerObservation = nil
        deadline.cancel()
        freezeDeadline.cancel()
        tabHover.cancel()
        workspaceHover.cancel()
    }

    /// Applies every loaded cmux.json snapshot's `browser.hibernation`.
    func follow(_ settings: SettingsController) {
        settingsObservation?.cancel()
        settingsObservation = Task { [weak self] in
            for await setting in ObservationStream({ settings.snapshot.browserHibernation }) {
                self?.apply(setting)
            }
        }
    }

    func apply(_ setting: BrowserHibernationSetting) {
        guard setting != self.setting else { return }
        self.setting = setting
        agentPages?.update(setting: setting, pressure: pressure)
        refreshNeighbors(replans: false)
        replan()
    }

    func pressureDidChange(_ level: MemoryPressureLevel) {
        guard level != pressure else { return }
        pressure = level
        logger.notice("memory pressure \(level.rawValue, privacy: .public)")
        onPressureChange?(level)
        agentPages?.update(setting: setting, pressure: pressure)
        refreshNeighbors(replans: false)
        replan()
        refreshMemoryIfNeeded()
    }

    /// Under memory pressure, samples the tabs' memory when the last sample is stale, then
    /// replans with it (the heaviest of equally idle pages goes first).
    func refreshMemoryIfNeeded() {
        guard pressure != .normal, let measureMemory, !measuringMemory else { return }
        if let at = memoryMeasuredAt, (now() - at).seconds < Self.memoryMaxAge { return }
        measuringMemory = true
        Task { @MainActor [weak self] in
            let sample = await measureMemory()
            guard let self else { return }
            self.measuringMemory = false
            self.memoryBytes = sample
            self.memoryMeasuredAt = self.now()
            self.replan()
        }
    }

    /// The host of the page tab `key` shows (Never Hibernate This Site); nil for none.
    func host(of key: String) -> String? {
        guard let host = cache?.browsers[key]?.tab.state.url?.host(), !host.isEmpty else { return nil }
        return host
    }

    /// An agent took (`held`) or let go of tab `key`'s browser lease. A leased page never
    /// freezes or hibernates; it thaws at once so the agent's next call runs.
    func noteLease(_ key: String, held: Bool) {
        if held {
            guard leased.insert(key).inserted else { return }
            thaw(key)
        } else {
            guard leased.remove(key) != nil else { return }
            if exemptions[key] == .agentLease { exemptions[key] = nil }
            // The agent left it: its hidden clock starts now.
            if cache?.lifecycle.phase(key) == .mountedHidden { history.hiddenAt[key] = now() }
        }
        replan()
    }

    // MARK: Lifecycle notifications (from TabContentCache effects)

    func tabDidHide(_ key: String) {
        guard cache?.browsers[key] != nil else { return }
        history.hiddenAt[key] = now()
        replan()
    }

    func tabDidShow(_ key: String) {
        if frozen.contains(key) { coldShows += 1 }
        thaw(key)
        history.freezeKeptAt[key] = nil
        history.probeHistory.clearMisses(key)
        history.hoveredAt[key] = nil
        hoverRestores.drop(key)
        history.hiddenAt[key] = nil
        prepared[key] = nil
        exemptions[key] = nil
        history.probeKeptAt[key] = nil
        askedBeforeUnload.remove(key)
        discardedByUser.remove(key)
        workspaceDue.remove(key)
        noteFocus(key, at: now())
    }

    /// Records a show of tab `key` for its ranking.
    func noteFocus(_ key: String, at now: ContinuousClock.Instant) { history.focusHistory.note(key, at: now) }

    /// Shows of tab `key` within `FocusHistory.window` of `now`.
    func recentFocusCount(_ key: String, now: ContinuousClock.Instant) -> Int { history.focusHistory.count(key, now: now) }

    /// An agent acted on tab `key` (`cmux browser`, MCP, the browser REPL):
    /// a hidden page's clock starts again, so a page an agent drives in the
    /// background does not hibernate between two of its calls, and a page an
    /// agent woke sleeps again once the agent leaves it alone that long.
    func noteAgentUse(_ key: String) {
        guard let cache, cache.browsers[key] != nil else { return }
        history.agentUsedAt[key] = now()
        // Before the agent's call goes out: a frozen page runs no script.
        thaw(key)
        guard cache.lifecycle.phase(key) == .mountedHidden else { return }
        history.hiddenAt[key] = now()
        replan()
    }

    func forget(_ key: String) {
        agentPages?.pages.forget(key)
        cache?.dormantTabs.set(key, false)
        history.hiddenAt[key] = nil
        history.agentUsedAt[key] = nil
        prepared[key] = nil
        probing.remove(key)
        askedBeforeUnload.remove(key)
        discardedByUser.remove(key)
        workspaceDue.remove(key)
        prewarmCauses[key] = nil
        exemptions[key] = nil
        frozen.remove(key)
        freezeProbing.remove(key)
        history.freezeKeptAt[key] = nil
        history.probeHistory.forget(key)
        history.hoveredAt[key] = nil
        hoverRestores.drop(key)
        awakeNeighbors.remove(key)
        history.focusHistory.forget(key)
        leased.remove(key)
        memoryBytes[key] = nil
        history.probeKeptAt[key] = nil
        snapshots.remove(key)
        wakeLog.forget(key)
    }

}
