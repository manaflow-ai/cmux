import CmuxNextAgentActivity
public import CmuxNextAgentLanes
public import CmuxNextAgentPane
public import CmuxNextBridge
public import CmuxNextCompat
public import CmuxNextDaemonService
public import CmuxNextFavicons
public import CmuxNextLayout
public import CmuxNextSettings
public import CmuxNextSidebar
public import CmuxNextTabs
import os

/// What the wiring of the app's sidebar row changes needs of the composition root: its one ``rowChanges``, and
/// the stores a row reads that only the root can reach. The root conforms with one-line forwards; the wiring
/// itself (``wireRowKeys()``, ``rowSinks``, ``observeSharedRowInputs()``, ``sidebarPerf(reset:audit:)``) is here.
@MainActor
public protocol SidebarRowKeysHost: AnyObject, Sendable {
    /// The app's one set of sidebar row changes: the root instance (`WorkspaceRowChanges(root: true)`).
    var rowChanges: WorkspaceRowChanges { get }
    /// The one observer of the values every row reads, over ``rowChanges``.
    var sharedRowInputs: SidebarSharedRowInputs { get }
    var cloudStartTitles: AgentCloudStartTitles { get }
    var harnessIcons: HarnessIconBook { get }
    var favicons: TabFaviconStore { get }
    /// Set after launch, and replaceable (``settingsRowInput``).
    var settings: SettingsController? { get }

    /// Every machine's daemon service, now.
    var rowDaemons: [DaemonService] { get }
    var rowWindowRegistry: WindowRegistryStore { get }
    /// Each window's tab memory, by its window's id.
    var rowWindowSelections: [String: TabSelectionMemory] { get }
    /// Every open window's row feed.
    var rowFeeds: [SidebarRowFeed] { get }
    /// The sink of the app-wide decoded icon images, a store of the app's own module.
    var iconImageRows: WorkspaceRowChanges { get }
    func setIconImageRows(_ rows: WorkspaceRowChanges)

    /// The tab store's chats shown in place of a Mac tab. Reading it makes the tab store.
    var frontedChats: CloudFrontedChats { get }
    // The tab store's parts a row reads, nil until the app made the store: asking never makes it.
    var madeFrontedChats: CloudFrontedChats? { get }
    var madeTerminalChat: TerminalChatTabs? { get }
    var madePageTabs: NewTabPageIDs? { get }
    var madeUnsentDrafts: AgentUnsentDrafts? { get }
    /// The stable id of tab `id` in the tab store, nil until the app made the store.
    func madeTabResolved(_ id: String) -> String?

    // Observed reads of the root's own stores, each the whole of what every row reads of it.
    /// The machine lists (a row reads its machine's name and kind).
    func readRowMachines()
    func readRowBrowserProfiles()
    /// The Home conversations, and the Chiefs' names, Cloud records and faces.
    func readRowHome()
}

extension SidebarRowKeysHost {
    /// Hands ``rowChanges`` to the stores made before the app, installs the resolvers and checks every sink
    /// (``detachedRowSinks``); once, where the root's `init` ends.
    public func wireRowKeys() {
        // The app-wide instances a row reads: each takes the root's sink here, and is listed in `rowSinks`.
        // One that gains `rows` later: one line here, one in `rowSinks`.
        AgentTurnStateStore.shared.rows = rowChanges
        ProgramStatusSeenStore.shared.rows = rowChanges
        StatusMapping.shared.rows = rowChanges
        AgentLaneStore.shared.rows = rowChanges
        AgentLaneStore.chief.rows = rowChanges
        AgentPriorityMarks.shared.rows = rowChanges
        SubagentTabTitles.shared.rows = rowChanges
        setIconImageRows(rowChanges)
        var resolvers = SidebarRowResolvers(stores: { [weak self] in self?.rowDaemons.map(\.store) ?? [] })
        resolvers.renamedTab = { [weak self] id in self?.madeTabResolved(id) }
        // A Cloud chat a Mac tab shows in place: the Mac tab's workspace reads the Cloud tab and its workspace.
        resolvers.macTabsShowing = { [weak self] id in (self?.madeFrontedChats?.mac(showingTab: id)).map { [$0.key] } ?? [] }
        resolvers.macTabShowingWorkspace = { [weak self] id in self?.madeFrontedChats?.mac(showingWorkspace: id)?.key }
        // A chat a terminal wears the look of: the terminal's workspace reads the chat's lane.
        resolvers.surfacesWearing = { [weak self] id in self?.madeTerminalChat?.surfaces(wearing: id).map(\.rawValue) ?? [] }
        resolvers.install(in: rowChanges)
        // A store on another sink writes what no row feed hears: its rows go stale with no error of their own. So
        // the launch names each one in the error log, a debug build stops on it, and `debug.sidebar_perf` counts
        // them at every call (`row_keys_detached`); `SidebarRowSinkWiringTests` is the gate.
        let detached = detachedRowSinks
        guard !detached.isEmpty else { return }
        let names = detached.joined(separator: ", ")
        Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.row-keys")
            .error("sidebar row changes: not reporting to the root's rowChanges: \(names, privacy: .public)")
        assertionFailure("sidebar row changes: not reporting to the root's rowChanges: \(names)")
    }

    /// Every store a sidebar row reads that exists now, by name, with the sink it reports to. Each store the app
    /// makes took ``rowChanges`` in its `init`; the app-wide instances took it in ``wireRowKeys()``.
    public var rowSinks: [(store: String, sink: WorkspaceRowChanges)] {
        var sinks: [(store: String, sink: WorkspaceRowChanges)] = [
            ("AgentTurnStateStore.shared", AgentTurnStateStore.shared.rows),
            ("ProgramStatusSeenStore.shared", ProgramStatusSeenStore.shared.rows),
            ("StatusMapping.shared (SidebarStatusSeenStore)", StatusMapping.shared.rows),
            ("IconAssetImages.shared", iconImageRows),
            ("AgentLaneStore.shared", AgentLaneStore.shared.rows),
            ("AgentLaneStore.chief", AgentLaneStore.chief.rows),
            ("AgentPriorityMarks.shared", AgentPriorityMarks.shared.rows),
            ("SubagentTabTitles.shared", SubagentTabTitles.shared.rows),
            ("AgentCloudStartTitles", cloudStartTitles.rows),
            ("WindowRegistryStore", rowWindowRegistry.rows),
        ]
        sinks += rowDaemons.map { ("DaemonStore(\($0.machineID))", $0.store.rows) }
        sinks += rowWindowSelections.map { ("TabSelectionMemory(window \($0.key))", $0.value.rows) }
        if let pages = madePageTabs { sinks.append(("NewTabPageIDs", pages.rows)) }
        if let drafts = madeUnsentDrafts { sinks.append(("AgentUnsentDrafts", drafts.rows)) }
        if let chats = madeTerminalChat { sinks.append(("TerminalChatTabs", chats.rows)) }
        return sinks
    }

    /// The names of the stores in ``rowSinks`` that do not report to the root's ``rowChanges`` (none, in a wired app).
    public var detachedRowSinks: [String] {
        let root = rowChanges
        return (root.isRoot ? [] : ["AppServices.rowChanges (not the root instance)"]) + rowSinks.filter { $0.sink !== root }.map(\.store).sorted()
    }

    /// `debug.sidebar_perf`: the sidebar's work counters with the row changes' (`row_keys_*`: reports published,
    /// workspaces named, each all-rows cause, audit misses), and per window feed the rows mapped by a name
    /// (`row_maps_named`) and by an observation only (`row_maps_heard`, audited feeds). `audit`: turns every window's
    /// audit of the keyed sources on or off first (a Release build runs without it), so a bench run can assert zero
    /// misses; `row_keys_audited` says how many windows audit now. `row_keys_detached`: how many stores do not report
    /// to the root's ``rowChanges`` now (``detachedRowSinks``, counted at each call, so the windows and the tab store
    /// made after launch are in it): zero in a wired app.
    public func sidebarPerf(reset: Bool, audit: Bool?) -> [String: Int] {
        let feeds = rowFeeds
        if let audit { for feed in feeds { feed.audit(audit) } }
        var report = SidebarView.perfCounters(reset: reset, rows: rowChanges)
        report["row_keys_audited"] = feeds.count(where: \.audits)
        report["row_keys_missed_rows"] = feeds.reduce(0) { $0 + $1.keyMisses.count }
        report["row_keys_detached"] = detachedRowSinks.count
        return report
    }
}
