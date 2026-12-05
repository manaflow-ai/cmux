import CmuxNextCompat
import CmuxNextDesign
public import Foundation
public import Observation

/// A Cloud chat started from this Mac's tab shows in that tab, in place (cmux#47677). The chat runs in its own
/// workspace on the Cloud machine (a workspace never mixes machines), but that workspace stays out of every
/// window: no new row, nothing at the sidebar's end, no switch. The Mac tab keeps its pane, its row and its place
/// in the strip, and draws the Cloud tab's page and title.
///
/// Closing the Mac tab ends the Cloud chat's workspace (``closeCloud``); the Cloud tab going (its machine deleted)
/// lets the Mac tab show its own page again (``reshow``). Kept across relaunches in `defaults`.
@MainActor
@Observable
public final class CloudFrontedChats {
    public typealias Front = AgentTabCloudFront

    private nonisolated struct Entry: Codable, Sendable { let machine: String; let key: String; let front: Front }

    /// The kept list, encoded and decoded off the main actor's isolation (a JSON round trip is not main-actor work).
    private nonisolated enum Kept {
        static func entries(_ data: Data) -> [Entry]? { try? JSONDecoder().decode([Entry].self, from: data) }
        static func data(_ entries: [Entry]) -> Data? { try? JSONEncoder().encode(entries) }
    }

    public static let defaultsKey = "cmux.cloud.frontedChats"

    /// Every front, observed whole: only the readers of every front read it (the machine watch, the Mac tab of a
    /// Cloud tab). A tab's title reads ``front(ofTab:machine:)``, one tab id's cell, so a front of one tab wakes the
    /// readers of that tab only, never every tab's title (each sidebar row, each workspace's link places).
    private var fronts: [AgentTabKey: Front] = [:]
    /// The fronts by Mac tab id, then machine: one cell per tab id a title read (``front(ofTab:machine:)``), kept
    /// for the run like the slots of every `ObservedMap`, so a front that comes later wakes that tab's readers.
    private let byTab = ObservedMap<String, [String: Front]>()
    /// Workspaces a start is making for a Mac tab, held before they list (``hold(_:)``); readers read ``workspaceIDs``.
    @ObservationIgnored private var making: Set<String> = []
    /// Whether any Mac tab shows a Cloud chat or a start makes one, stored: written only when it flips.
    public private(set) var hasFronts = false
    /// The Cloud workspaces no window may take: each front's, and each one a start is making for a Mac tab. Stored and
    /// written only when it changes, so a window's reconcile neither builds it nor wakes for a write that changes nothing.
    public private(set) var workspaceIDs: Set<String> = []
    /// Provisional Mac tab ids the store renamed, to the id it gave each (``rekey(_:to:)``): kept past the tab
    /// store's own alias, which goes once the provisional tab does, long before a slow Cloud start fronts it.
    @ObservationIgnored private var renamed: [AgentTabKey: AgentTabKey] = [:]
    /// Where the fronts are kept; nil keeps them in memory (tests).
    @ObservationIgnored public var defaults: @MainActor () -> UserDefaults? = { nil }
    /// Ends a Cloud chat whose Mac tab closed: its workspace on its machine.
    @ObservationIgnored public var closeCloud: @MainActor (Front) -> Void = { _ in }
    /// Draws Mac tab `mac` again (its panes' `showSelected`) once Cloud tab `cloud`, the chat it showed, went.
    @ObservationIgnored public var reshow: @MainActor (_ mac: AgentTabKey, _ cloud: AgentTabKey) -> Void = { _, _ in }
    /// Whether the Cloud chat of `front` can draw its own page now (``CloudFrontedChatAvailability/pageReady(connected:liveTabListLoaded:chatListed:)``
    /// in the app); until it can, the Mac tab shows the machine's notice (paused, connecting) instead of a page made without the chat.
    @ObservationIgnored public var chatReady: @MainActor (Front) -> Bool = { _ in true }
    /// Each fronted machine whose ended link connects again on its own (``CloudFrontedReconnect``), until it is up.
    @ObservationIgnored private var reconnects: [String: CloudFrontedReconnect] = [:]
    /// The clock the reconnects' backoff and quiet bound run on (a test's manual clock).
    @ObservationIgnored private let clock: any Clock<Duration>
    /// Observes fronted Cloud machines' connection and live-tab-list changes to redraw fronted Mac tabs.
    @ObservationIgnored private var machineObserver: Task<Void, Never>?
    /// One-shot observer that prunes stale persisted fronts once this Mac's live tree loads.
    @ObservationIgnored private var pruneObserver: Task<Void, Never>?

    /// Opens a tool on a Cloud chat's machine (the app's `CloudFrontedChats.openTool`); a test records the opens here.
    /// `browser`: the Browser, else the Terminal; `typing`: text the terminal types once made.
    @ObservationIgnored public var openToolOverride: (@MainActor (_ browser: Bool, _ chat: AgentTabKey, _ cwd: String?, _ typing: String?) -> Bool?)?
    /// Makes a person's terminal or browser from a pane showing a Cloud tab on that tab's machine, in the place this Mac's
    /// own rule picked for it (the app's `CloudFrontedChats.CloudTool`); a test records the place here instead. `pane`:
    /// the daemon pane id it lands in, or splits; `split`: the new pane's side (`right`, `down`, `left`, `up`), nil for a tab.
    @ObservationIgnored public var placedToolOverride: (@MainActor (_ browser: Bool, _ chat: AgentTabKey, _ pane: String, _ split: String?) -> Bool)?
    /// The Cloud chat each native New Tab page was opened from, by page tab: its picks open on that chat's machine (cmux#57249).
    @ObservationIgnored public var pageOrigins: [String: AgentTabKey] = [:]

    public init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    public var isEmpty: Bool { !hasFronts }

    /// The Cloud machine IDs currently fronted by any Mac tab.
    public var frontedMachineIDs: Set<String> { Set(fronts.values.map(\.machine)) }

    /// The Cloud chat Mac tab `mac` shows, if it shows one; observes that tab id only.
    public func front(of mac: AgentTabKey) -> Front? { byTab[mac.key]?[mac.machine] }

    /// The Cloud chat the Mac tab with id `tab` shows, if it shows one; observes that tab id only. `machine`, the
    /// machine that lists the tab, is asked only when a front holds that id.
    public func front(ofTab tab: String, machine: () -> String?) -> Front? {
        guard let ofTab = byTab[tab], let listing = machine() else { return nil }
        return ofTab[listing]
    }

    /// The Mac tab that shows Cloud tab `cloud`.
    public func mac(showing cloud: AgentTabKey) -> AgentTabKey? { fronts.first { $0.value.tab == cloud }?.key }

    /// The Mac tab that shows the chat of Cloud workspace `workspace`.
    public func mac(showingWorkspace workspace: String) -> AgentTabKey? { fronts.first { $0.value.workspace == workspace }?.key }

    /// Every Mac tab currently fronting a Cloud chat on `machine`.
    public func macs(onMachine machine: String) -> [AgentTabKey] {
        fronts.compactMap { $0.value.machine == machine ? $0.key : nil }
            .sorted { ($0.machine, $0.key) < ($1.machine, $1.key) }
    }

    /// Every `(mac, front)` pairing currently fronting a Cloud chat on `machine`.
    public func fronts(onMachine machine: String) -> [(mac: AgentTabKey, front: Front)] {
        fronts.compactMap { $0.value.machine == machine ? ($0.key, $0.value) : nil }
            .sorted { ($0.mac.machine, $0.mac.key) < ($1.mac.machine, $1.mac.key) }
    }

    /// The Cloud tab keys fronted on `machine`, each once: two Mac tabs can front the same Cloud tab (a retried
    /// start, a stale kept entry), so a per-front list repeats keys and a dictionary built from it would trap.
    public func cloudTabKeys(onMachine machine: String) -> Set<String> {
        Set(fronts.values.lazy.filter { $0.machine == machine }.map(\.key))
    }

    /// `machine`'s link ended and nothing refused it for good: `attempt` connects again on its own after the shared
    /// backoff (``CloudFrontedReconnect``) until the link is up. A redraw only hands it the newest `attempt`. No
    /// Reconnect: Leo, 2026-11-22, "vacuous decisions like that should be just done".
    public func reconnect(machine: String, attempt: @escaping @MainActor () -> Void) {
        if let entry = reconnects[machine] { return entry.attempt(attempt) }
        let entry = CloudFrontedReconnect(clock: clock)
        reconnects[machine] = entry
        entry.attempt(attempt)
        entry.retry.failed()
    }

    /// `machine`'s reconnect while its link is down and connects again on its own; nil otherwise.
    public func reconnecting(_ machine: String) -> CloudFrontedReconnect? { reconnects.isEmpty ? nil : reconnects[machine] }

    /// Ends `machine`'s reconnect: its link is up again, refused for good, or the machine went. The next one starts over
    /// from the shortest spacing.
    public func clearAutoRetry(machine: String) {
        reconnects.removeValue(forKey: machine)?.retry.stop()
    }

    /// Ends the reconnect of each machine no Mac tab fronts any more.
    private func dropUnfrontedReconnects() {
        for machine in reconnects.keys where fronts(onMachine: machine).isEmpty { clearAutoRetry(machine: machine) }
    }

    /// Drops persisted fronts for Mac tabs on `machine` that no longer exist in its live tree.
    @discardableResult
    public func pruneMissingMacTabs(machine: String, existing: (String) -> Bool) -> Int {
        let stale = fronts.keys.filter { $0.machine == machine && !existing($0.key) }
        guard !stale.isEmpty else { return 0 }
        for mac in stale { set(mac, nil) }
        dropUnfrontedReconnects()
        persist()
        return stale.count
    }

    /// Treats a deleted Cloud machine the same as its Cloud tabs closing: unfronts every Mac tab on `machine` and reshows it.
    public func machineGone(_ machine: String) {
        let affected = fronts(onMachine: machine)
        guard !affected.isEmpty else { return }
        for (mac, _) in affected { set(mac, nil) }
        clearAutoRetry(machine: machine)
        persist()
        for (mac, front) in affected { reshow(mac, front.tab) }
    }

    /// Installs the observer tasks owned by this store (cancelling any previous ones).
    public func installObservers(machine: Task<Void, Never>, prune: Task<Void, Never>) {
        machineObserver?.cancel()
        pruneObserver?.cancel()
        machineObserver = machine
        pruneObserver = prune
    }

    /// Holds `workspace` out of every window while a start makes it. A start that fails keeps it held: its retry
    /// opens the same workspace, which never shows as a row.
    public func hold(_ workspace: String) { making.insert(workspace); held() }

    /// Mac tab `mac` shows `front` from now on. A start begun on a provisional tab (`pending_tab_…`, its creation
    /// not answered yet) fronts the tab it became (``rekey(_:to:)``).
    public func front(_ mac: AgentTabKey, with front: Front) {
        making.remove(front.workspace)
        set(current(mac), front)
        held()
        persist()
    }

    /// The store answered provisional Mac tab `old`'s creation as `new`: its front moves with it, and a start that
    /// fronts `old` later fronts `new`. A front kept under a provisional id is one no Mac tab ever looks up: the Mac
    /// tab drew its own blank page (session nil), and the Cloud chat's workspace, held out of every window for that
    /// front, showed nowhere (cmux#73990: a slow Mac daemon answers a new tab's creation after a Cloud start began).
    public func rekey(_ old: AgentTabKey, to new: AgentTabKey) {
        guard old != new else { return }
        if renamed.count >= Self.renamedLimit { renamed.removeAll() }
        renamed[old] = new
        // Read first: almost every renamed tab fronts nothing, and a write of the fronts wakes every reader of them.
        guard let front = fronts[old] else { return }
        set(old, nil)
        set(new, front)
        persist()
    }

    /// `mac` as it is now: the store's id of a provisional tab it renamed (``rekey(_:to:)``), else `mac`.
    public func current(_ mac: AgentTabKey) -> AgentTabKey { renamed.isEmpty ? mac : renamed[mac] ?? mac }

    /// The most renames kept for a start still on its way: a start runs for minutes at most, far fewer renames.
    static let renamedLimit = 256

    /// A tab went (no store lists it): a Mac tab's Cloud chat ends with it; a Cloud tab's Mac tab shows its own page.
    public func gone(_ tab: AgentTabKey) {
        // Read first: most tabs that go are no front and show none. `removeValue(forKey:)` of a key the
        // dictionary does not hold is still a write to an observed property, and that write ends every tracking
        // that read the fronts (each sidebar row's name, each window's held workspaces), which all run again.
        // Measured 2026-12-03 in a session of about 1,200 workspaces: 13% of the main thread's busy samples
        // stood in that write's cancels, one per closed or released tab.
        if let front = fronts[tab] {
            set(tab, nil)
            persist()
            dropUnfrontedReconnects()
            closeCloud(front)
        } else if let mac = mac(showing: tab) {
            set(mac, nil)
            persist()
            dropUnfrontedReconnects()
            reshow(mac, tab)
        }
    }

    /// The fronts kept by the last run.
    public func restore() {
        guard let data = defaults()?.data(forKey: Self.defaultsKey), let entries = Kept.entries(data) else { return }
        for entry in entries { set(AgentTabKey(machine: entry.machine, key: entry.key), entry.front) }
    }

    /// Mac tab `mac` shows `front` (nil: none) from now: the whole list, that tab id's cell and the stored flags, each
    /// written only when it changes.
    private func set(_ mac: AgentTabKey, _ front: Front?) {
        guard fronts[mac] != front else { return }
        fronts[mac] = front
        var ofTab: [String: Front] = [:]
        for (key, value) in fronts where key.key == mac.key { ofTab[key.machine] = value }
        byTab[mac.key] = ofTab.isEmpty ? nil : ofTab
        held()
    }

    /// Writes ``hasFronts`` and ``workspaceIDs`` from the fronts and the held workspaces, each only when it changed.
    private func held() {
        let any = !fronts.isEmpty || !making.isEmpty
        if hasFronts != any { hasFronts = any }
        let ids = making.union(fronts.values.map(\.workspace))
        if workspaceIDs != ids { workspaceIDs = ids }
    }

    private func persist() {
        guard let defaults = defaults() else { return }
        let entries = fronts.map { Entry(machine: $0.key.machine, key: $0.key.key, front: $0.value) }.sorted { ($0.machine, $0.key) < ($1.machine, $1.key) }
        if entries.isEmpty { defaults.removeObject(forKey: Self.defaultsKey) } else if let data = Kept.data(entries) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// A fronted Cloud machine's ended link, connected again on its own: an ``AutoRetry`` (the shared jittered backoff,
/// only while a notice of the machine is in sight). Each attempt counts as failed until the link is up. Its notices say the link is
/// down only once the failures lasted the shared bound (``showsNotice``), with no button: it keeps trying.
@MainActor
public final class CloudFrontedReconnect {
    let retry: AutoRetry
    private var noticesInSight = 0

    init(clock: any Clock<Duration>) { retry = AutoRetry(owner: "cloud.frontedChat.reconnect", clock: clock) }

    /// The failures lasted the shared bound: the notice says the link is down.
    public var showsNotice: Bool { retry.showsNotice }

    /// A notice of the machine came into sight or left it. One coming into sight runs a paused reconnect at once; the
    /// last one leaving pauses it only when its next attempt is due (``attempt(_:)``), so a redraw that swaps one
    /// notice for another neither pauses the reconnect nor runs an attempt early.
    public func sight(_ visible: Bool) {
        noticesInSight = max(0, noticesInSight + (visible ? 1 : -1))
        if visible { retry.setInSight(true) }
    }

    /// What its notices tell their sight to (``sight(_:)``), holding it weakly.
    public var sightChanged: @MainActor (Bool) -> Void { { [weak self] visible in self?.sight(visible) } }

    /// Its attempt: `connect` while a notice of the machine is in sight, and the next attempt scheduled at once, so a
    /// connect that fails late or never starts (refused while one runs) never ends the loop; the link coming up ends it
    /// (``CloudFrontedChats/clearAutoRetry(machine:)``). With no notice in sight the reconnect pauses until one is.
    func attempt(_ connect: @escaping @MainActor () -> Void) {
        retry.setAttempt { [weak self] in
            guard let self else { return }
            guard noticesInSight > 0 else { return retry.setInSight(false) }
            connect()
            retry.failed()
        }
    }
}
