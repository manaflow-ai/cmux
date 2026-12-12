public import CmuxNextDesign
public import CoreGraphics
public import Foundation

/// Row metrics. Values come from CmuxNextDesign `Metrics` tokens; see
/// `standard`. Kept as a plain value so layout stays pure.
public nonisolated struct SidebarLayoutMetrics: Hashable, Sendable, Encodable {
    public var topPadding: CGFloat
    public var bottomPadding: CGFloat
    public var sectionHeaderHeight: CGFloat
    public var sectionSpacing: CGFloat
    /// A group or folder header: always the density's workspace row height (`rowStep`), never a
    /// number of its own (Lawrence 2026-10-19 and 2026-10-22: a header is exactly as tall as a
    /// workspace row at every density).
    public var groupHeaderHeight: CGFloat { rowStep }
    /// Expanded density (`sidebar.density` expanded, not Minimal Mode): every workspace row has a
    /// second line, so rows and group headers take two lines (`expanded`).
    public var twoLineRows = false
    /// The one height a group header and a workspace row with the density's usual lines share:
    /// one line, or two in Expanded. A row with more lines (a meta line, a status block) grows from it.
    public var rowStep: CGFloat { twoLineRows ? rowHeightWithSubtitle : rowHeight }
    /// Workspace row with one line.
    public var rowHeight: CGFloat
    /// Workspace row with a secondary detail line.
    public var rowHeightWithSubtitle: CGFloat
    /// The one gap between consecutive rows: a group's last member, a folder's last row and the
    /// Pinned block's last row take it too, never a padding of their own (Leo 2026-10-21).
    public var rowSpacing: CGFloat
    public var emptySectionHeight: CGFloat
    /// One line of a row's status block (`WorkspaceRowContent.status`).
    public var statusLineHeight: CGFloat = 14
    /// The progress bar's slot in a status block.
    public var progressBarHeight: CGFloat = 8
    /// Below a status block, above the row's bottom edge.
    public var statusBottomPadding: CGFloat = 4

    public init(
        topPadding: CGFloat, bottomPadding: CGFloat, sectionHeaderHeight: CGFloat, sectionSpacing: CGFloat,
        rowHeight: CGFloat, rowHeightWithSubtitle: CGFloat, rowSpacing: CGFloat,
        emptySectionHeight: CGFloat
    ) {
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
        self.sectionHeaderHeight = sectionHeaderHeight
        self.sectionSpacing = sectionSpacing
        self.rowHeight = rowHeight
        self.rowHeightWithSubtitle = rowHeightWithSubtitle
        self.rowSpacing = rowSpacing
        self.emptySectionHeight = emptySectionHeight
    }

    /// Expanded density's metrics: rows and group headers are two lines tall (`rowStep`).
    public var expanded: SidebarLayoutMetrics {
        var m = self
        m.twoLineRows = true
        return m
    }

    /// The metrics a layout under `o` uses: Expanded's two-line rows (not with workspaces as tabs,
    /// whose rows are one line at any density). Every place that sizes list rows reads this, so a
    /// header and a row cannot take different steps. Minimal Mode (`sidebar.minimal`) only hides
    /// chrome until hover and never changes density (Lawrence 2026-11-15).
    public func resolved(for o: SidebarLayoutOptions) -> SidebarLayoutMetrics {
        return o.expanded && !o.workspacesAsTabs ? expanded : self
    }

    /// One line, two, or three (an expanded row's meta line adds one more line's height), never
    /// shorter than `rowStep`: in Expanded a row without a preview line keeps the two-line height.
    func height(for content: WorkspaceRowContent) -> CGFloat {
        if let reserved = content.reservedHeight, reserved.isFinite, reserved > 0 { return reserved }
        let lines = (content.detail == nil ? 0 : 1) + (content.meta == nil ? 0 : 1)
        return max(rowStep, rowHeight + CGFloat(lines) * (rowHeightWithSubtitle - rowHeight)) + statusHeight(content)
    }

    /// The status block under the title lines: its text lines, the bar's
    /// slot when the row has progress, and a bottom padding; 0 without one.
    public func statusHeight(_ content: WorkspaceRowContent) -> CGFloat {
        guard let status = content.status else { return 0 }
        return CGFloat(status.lines.count) * statusLineHeight + (content.progress == nil ? 0 : progressBarHeight) + statusBottomPadding
    }
}

/// Inputs that change the layout besides the tree itself.
public nonisolated struct SidebarLayoutOptions: Hashable, Sendable {
    /// Workspaces removed from the layout (being dragged).
    public var excludedWorkspaces: Set<WorkspaceID> = []
    /// A group removed from the layout with its children (being dragged).
    public var excludedGroup: GroupID?
    /// A listed document item removed from the layout (being dragged).
    public var excludedItem: String?
    /// The height of each document section's block (its items in its own arrangement), by section id; a later run
    /// of a band (`blockRuns`) by its own key.
    public var blockHeights: [String: CGFloat] = [:]
    /// A relaunch's held lead (`SidebarListLaunch.lead`): block rows at their saved places before any section, the
    /// sections' rows from `rowsStart`, while the document that draws them is not back (`SidebarLaunchLead.place`).
    public var lead: SidebarLaunchLead?
    /// The block rows a band section draws under its groups, by section id: the keys of its runs after the leading
    /// one, in document order (`SidebarBandRuns`). Each draws under the rows of the group its key names. No entry:
    /// the section's items are one block, before its groups.
    public var blockRuns: [String: [String]] = [:]
    /// The drop gap among a band section's groups opens right under the group before it, above the run that
    /// follows that group (a drop right after the group); false: right above the group it opens before.
    public var gapLeadsRuns = false
    /// Document sections folded by their header: their groups do not list.
    public var collapsedDocSections: Set<String> = []
    /// Document sections whose block draws no item (at most a title) during a drag: each opens a one-row drop
    /// zone under its title. A section the drag empties keeps it in the dragged rows' place; an empty section has
    /// one only while the drag reaches it (`SidebarEmptyZones`).
    public var emptyDocSections: Set<String> = []
    /// When set, only these workspaces show; containers force-expand.
    public var filterMatches: Set<WorkspaceID>?
    /// Show the drop zone for an empty pinned section: only while a drag reaches the list's top edge
    /// (`SidebarEmptyZones`), or for a drag that empties it, never for a drag's start alone.
    public var showEmptyPinned = false
    /// Live gap to open, and its height.
    public var gap: DropPosition?
    public var gapHeight: CGFloat = 0
    /// With `sidebar.groupByComputer`, show the machine header even when
    /// only one machine is listed, titled "Projects" (the sidebar list sets
    /// it). One list (the default) never shows it (cx-mdo0).
    public var showsSoleMachineHeader = false
    /// One workspace list (`sidebar.groupByComputer` off): machine sections
    /// show no header and no gap between them, and a row of a computer other
    /// than this Mac names it (and a failed connection) in its machine mark,
    /// hover card and accessibility label, and an expanded row's meta line.
    public var flattensMachines = false
    /// In one list, the status a computer's rows name after its name when it
    /// cannot connect until the person acts ("Failed to start"; cx-mdo0).
    /// Localized by the model, so the layout stays nonisolated.
    public var machineStatusLabels: [MachineID: String] = [:]
    /// The machines whose rows carry their mark (SidebarMachineMark), when more than one is
    /// listed: the others, and this Mac with `sidebar.showLocalMachine`. Empty with one machine,
    /// where a mark would tell nothing.
    public var machines: [MachineID: SidebarMachine] = [:]
    /// The Cloud machines listed: their rows never draw their machine's name, and no cloud either (cmux#55668: the cloud
    /// belongs only to a Cloud chat's tab, never to a sidebar row).
    public var cloudMachines: Set<MachineID> = []
    /// The workspace shown in the window. The list's folds keep its row out of "Done (N)", "Show N more" and the
    /// Archive while it is active. A collapsed group hides it with its other members: it draws its header alone.
    public var activeWorkspaceID: WorkspaceID?
    /// What workspace rows show (`sidebar.workspaceRow.*`).
    public var workspaceRow = WorkspaceRowPreferences.defaults
    /// Expanded rows (`sidebar.density`): `WorkspaceRowContent(expanded:)`.
    public var expanded = false
    /// Workspaces as tabs (`SidebarTunables.workspacesAsTabs`): every workspace row is one line.
    public var workspacesAsTabs = false
    /// Row badges draw each state apart (`sidebar.detailedStatusIcons`), not Working or Ready only.
    public var detailedStatus = false
    /// Rows show when they last changed (`sidebar.showTimestamps`): an expanded row's age and a
    /// compact row's dim time on the name's line. Off by default (Lawrence 2026-10-19): no row
    /// draws a time unless the user picks the Last Activity element.
    public var showsTimestamps = false
    /// `sidebar.showColors`: off, a row draws no workspace color (`WorkspaceIcon.uncolored`).
    public var showsColors = true
    /// `workspaceColors.indicatorStyle`: a colored row's glass tint, dot, leading rail or full-row fill (#25653).
    public var colorIndicator: WorkspaceColorIndicatorStyle = .glass
    /// The start of today: the last-activity element shows a time for today,
    /// else a date. A day, not the current time, so options stay equal.
    /// With `relativeTimes`, the current minute instead.
    public var now = Date(timeIntervalSince1970: 0)
    /// `sidebar.relativeTimestamps` (with `showsTimestamps`): a change today reads as its age
    /// (`5m`, `2h`) counted from `now`, not its time.
    public var relativeTimes = false
    /// Age labels this pass made, shared by its rows (a label per row was most of a 10k group's layout).
    var ages = AgeTextCache()
    /// Each row's base content, kept by the model across passes (``RowContentCache``); a fresh one when none is handed in.
    var rowContents = RowContentCache()
    /// The replies of the `sidebar_list_rules` folds, kept by the model across passes (``RustReplyCache``).
    var listRules = RustReplyCache<ListRule, ListReply>()
    /// The `row_chip` rule's answers of these options (`WorkspaceRowContent.rowChip`): each state asked of Rust once and
    /// kept. Nil asks for every row of every layout: `CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=0` in the app's environment.
    var rowChips: RustReplyCache<String?, Bool>? = SidebarLayoutOptions.memoizesRowChips ? RustReplyCache() : nil
    static let memoizesRowChips = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO"] != "0"
    /// The workspace list is hidden (`sidebar.showProjects` off): no rows.
    public var hidesWorkspaces = false
    /// `sidebar.groupBy`. Group by Folder: the only machine's loose rows sit under a header per
    /// `SidebarWorkspace.folder`, in first-seen order. Group by Status: `SidebarLayout+Status`.
    public var grouping = SidebarGrouping()
    /// `sidebar.sessionTree`: a workspace started by another's agent lists under it, and rows
    /// carry their pull requests and keycaps. Nil (off) draws the list as before.
    public var sessionTree: SidebarSessionTreeState?
    /// Each row's pull request badge, drawn with the tree off too.
    public var pullRequests: [WorkspaceID: SidebarPullRequestBadge] = [:]
    /// The session tree's keycaps: each workspace's Command-number (`SidebarItemOrder`).
    public var keycaps: [WorkspaceID: Int] = [:]
    /// The session tree: each started workspace's parent title, for a child that would draw its parent's
    /// name (`WorkspaceRowContent.subagentOf`).
    public var parentTitles: [WorkspaceID: String] = [:]
    /// The session tree's chat history (`SidebarChatHistoryState`): Pinned above the workspaces,
    /// Earlier under them. Nil (the tree off, or a filter) draws neither.
    public var chatHistory: SidebarChatHistoryState?
    /// The Done fold: workspaces marked Done fold into a "Done (N)" row at the end of their list. Off in the app
    /// (`SidebarModel.foldsDone`): a Done workspace keeps its place.
    public var foldsDone = false
    /// Settled chats (`sidebar.settleFinished`, `SidebarSettlePlanner`): these rows fold into a "Settled (N)" row at the
    /// end of their list, before the Done row. Empty (the setting off, the default) draws every row in place.
    public var settled: Set<WorkspaceID> = []
    /// Archived workspaces fold into an "Archived (N)" row at the end of their list, after the Done row (Lawrence
    /// 18470, gallery pick V2). Off (the default since ``sinksArchived``), they draw dimmed.
    public var foldsArchived = false
    /// Archived workspaces, links and wholly archived groups leave the sidebar for Settings > Sidebar > Archived
    /// workspaces (`SidebarLayout+ArchiveSection`, cmux#51635). Off by default since ``sinksArchived``: Settings keeps
    /// its list either way. On, it wins over ``foldsArchived`` and ``sinksArchived``.
    public var archiveSection = false
    /// Archived workspaces stay in their group (or their section's loose rows), draw dimmed and move to the end of it,
    /// in their manual order (`sinkingArchived`): the look before cmux#51635, restored by Aziz's ask of 2026-11-28. On
    /// by default. The selected one sinks too, so a click moves no row; a filter lists every row in place.
    public var sinksArchived = true
    /// The "Done (N)" and "Archived (N)" rows the person opened (by ``SidebarDoneFoldID/kind``): their workspaces list
    /// below them.
    public var openDoneFolds: Set<SidebarDoneFoldID> = []
    /// `sidebar.groupRowLimit`: a list longer than this shows its first rows and a "Show N more" row; 0 shows all.
    public var rowLimit = 0
    /// The lists whose "Show N more" row the person opened.
    public var openShowMore: Set<SidebarDoneFoldID> = []
    /// Each saved row's drawn height before the quit, by workspace (the layout cache's `row_heights`): a `.stale`
    /// row lays out at it (WorkspaceRowContent/reservedHeight); a live row at its own content's height.
    public var reservedHeights: [WorkspaceID: CGFloat] = [:]

    public init() {}
}

nonisolated extension SidebarLayoutOptions {
    /// Workspaces as tabs: the icon, the working spinner and the pull request badge, on the name's
    /// line with the status glyph and the unread mark (Claude desktop's chat list).
    static let tabRow = WorkspaceRowPreferences(base: WorkspaceRowElements(shown: [.icon, .working, .pullRequest]))

    /// What `ws`'s row draws under these options.
    func rowContent(_ ws: SidebarWorkspace, machine: String?) -> WorkspaceRowContent {
        rowContent(ws, machine: machine, cached: true)
    }

    private func rowContent(_ ws: SidebarWorkspace, machine: String?, cached: Bool) -> WorkspaceRowContent {
        var content = baseRowContent(ws, machine: machine, cached: cached)
        if ws.rowState == .stale, let reserved = reservedHeights[ws.id] { content.reservedHeight = reserved }
        content.detailedStatus = detailedStatus
        content.statusLeads = workspaceRow.statusPlacement == .leading
        content.machine = cloudMachines.contains(ws.machineID) ? nil : machines[ws.machineID].map(SidebarMachineMark.init)
        // Every mode (each density, workspaces as tabs), mark drawn or not: VoiceOver says the
        // computer and its status when it cannot connect, as no line does (review of #28510 at 58ee6d24).
        content.machineLabel = machine.flatMap { $0.isEmpty ? nil : $0 }
        if let sessionTree { content.keycap = keycaps[ws.id] }
        if let parent = parentTitles[ws.id], WorkspaceRowContent.sameTitle(ws.title, parent) { content.subagentOf = parent }
        // A chat's subagents draw no lines under its row (Leo 2026-11-25: "idk who asked for those in the sidebar"):
        // the failed ones count on the title line's failed mark, the rest show in the hover card and the chat.
        if !workspacesAsTabs, let subagents = ws.subagents { content.subagentsFailed = subagents.failedCount }
        let pullRequest = sessionTree?.pullRequests[ws.id] ?? pullRequests[ws.id]
        // Leo 2026-10-21, "REMOVE PR INDICATORS BY DEFAULT": every pull request mark on a row (the
        // hook's text and the read badge, tree or not) follows `sidebar.workspaceRow.pullRequest`,
        // off by default. The hover card keeps the pull request.
        if content.titleParts == nil, workspaceRow.resolved(for: ws.rowKind).shows(.pullRequest) {
            content.pullRequests = pullRequest
        } else {
            content.badge = nil
        }
        if !showsTimestamps { (content.time, content.badgeTime) = (nil, nil) }
        if !showsColors {
            content.icon = content.icon?.uncolored
        } else if colorIndicator != .dot,
                  let color = ws.color ?? ws.icon?.color ?? (pullRequest?.status == .passing ? .green : nil) {
            // The glass, the rail or the fill says the color, so a bare swatch would say it twice; a symbol or emoji stays.
            (content.rowColor, content.colorStyle) = (color, colorIndicator)
            if case .swatch? = content.icon { content.icon = nil }
        }
        // What the agent needs, for the row's accessibility label only: a row draws no status words
        // (Leo 2026-10-21), its badge's dot says it. Worded on the main actor by the row view.
        if let chip = WorkspaceRowContent.rowChip(ws.agentChip, memo: rowChips) { content.chip = chip }
        // A row that already has a second line says there what its agent does now; a one-line row
        // keeps its height, so rows do not grow and shrink as agents start and stop.
        if content.titleParts == nil, content.detail != nil, let step = ws.agentStep {
            (content.now, content.detail) = (step, step)
        }
        return content
    }

    /// `rowContent` for the one row a splice adds (`SidebarLayout.insertLoose`), made from the row and not looked up:
    /// the cache's key is the whole workspace value, and one row's change must not hash one (`RowContentCache`).
    func splicedRowContent(_ ws: SidebarWorkspace, machine: String?) -> WorkspaceRowContent {
        rowContent(ws, machine: machine, cached: false)
    }

    private func baseRowContent(_ ws: SidebarWorkspace, machine: String?, cached: Bool) -> WorkspaceRowContent {
        guard cached else { return makeBaseRowContent(ws, machine: machine) }
        let key = RowContentCache.Key(workspace: ws, machine: machine, asTabs: workspacesAsTabs, preferences: workspaceRow,
                                      expanded: expanded, now: now, relative: relativeTimes)
        return rowContents.content(key) { makeBaseRowContent(ws, machine: machine) }
    }

    private func makeBaseRowContent(_ ws: SidebarWorkspace, machine: String?) -> WorkspaceRowContent {
        SidebarPerfCounters.add(.rowContentsMade)
        // Workspaces as tabs: one line at any density; attention states (the needs-you mark) still show.
        if workspacesAsTabs {
            var content = WorkspaceRowContent(ws, preferences: Self.tabRow, now: now, ages: ages, relative: relativeTimes)
            (content.detail, content.status, content.trailingStatus, content.badgeTime) = (nil, nil, nil, nil)
            return content
        }
        if workspaceRow.layouts.layout(for: ws.rowKind, agent: ws.kindBrand) != nil {
            return WorkspaceRowContent(ws, preferences: workspaceRow, now: now, machine: machine, ages: ages)
        }
        if expanded {
            let shown = workspaceRow.resolved(for: ws.rowKind)
            return WorkspaceRowContent(expanded: ws, now: now, machine: machine, showsNotification: shown.shows(.notification),
                                       showsPullRequest: shown.shows(.pullRequest), ages: ages, relative: relativeTimes)
        }
        return WorkspaceRowContent(ws, preferences: workspaceRow, now: now, machine: machine, ages: ages, relative: relativeTimes)
    }
}

nonisolated extension SidebarLayoutOptions {
    /// Whether the list draws workspace `ws`: not dragged out, and a match while filtering.
    func visible(_ ws: SidebarWorkspace) -> Bool {
        !excludedWorkspaces.contains(ws.id) && (filterMatches?.contains(ws.id) ?? true)
    }
}
