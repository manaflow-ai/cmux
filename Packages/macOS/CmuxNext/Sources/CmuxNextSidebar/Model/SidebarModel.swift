public import CoreGraphics
public import CmuxNextCompat
public import CmuxNextDesign
public import Foundation
public import Observation

/// Input and UI state for one window's sidebar.
///
/// The App layer fills `sections` from daemon state (one machine section per
/// daemon, plus pinned) and sets `onIntent` to forward intents to the owning
/// daemon. Without an `onIntent` handler, intents apply locally, which is how
/// the mock runs standalone.
@Observable @MainActor
public final class SidebarModel {
    /// Pinned area first (optional), then one section per machine. A set is
    /// a structural change (`sectionsRevision` moves, the list reloads); a row
    /// content change goes through `patchWorkspaces` and reloads nothing.
    public var sections: [SidebarSection] {
        get {
            access(keyPath: \.sections)
            return storedSections
        }
        set { store(newValue, change: nil) }
    }

    /// Stores `newValue` as a structural set. `change`: the set's differences from the stored sections when the
    /// caller found them already (`reprojectSections`), so the rows are not read a second time.
    private func store(_ newValue: [SidebarSection], change: RustSidebarSections.Pair?) {
        // A group's indent comes only from the groups this list holds (`resolvingGroupDepths`).
        let newValue = newValue.map { $0.resolvingGroupDepths() }
        // An unchanged set is no structural change (an intent that edits nothing). Found by each section's changed
        // window: a row that is a copy of the stored one is not compared field by field.
        guard !(change ?? RustSidebarSections.Pair(from: storedSections, to: newValue)).isSame else { return }
        if !isReprojecting { sourceSections = newValue; sourceRowPatches.removeAll(keepingCapacity: true) }
        let paths = Self.groupPaths(in: newValue)
        withMutation(keyPath: \.sections) {
            storedSections = newValue
            groupPaths = paths
            sectionsRevision &+= 1
            structureRevision = sectionsRevision
        }
        rowIndex = nil
    }
    /// Rust-owned projection settings. The document remains the placement owner.
    public var sectionCustomization = SidebarProjectionCustomization.defaults {
        didSet {
            guard sectionCustomization != oldValue else { return }
            reprojectSections()
        }
    }
    @ObservationIgnored private var storedSections: [SidebarSection] { didSet { contentRevision &+= 1 } }
    /// The settled chats of `contentRevision` (`settledChats()`): one Rust call per change of the rows, not per layout.
    @ObservationIgnored var settleCache: (revision: UInt64, settled: Set<WorkspaceID>)?
    @ObservationIgnored var parentTitlesCache: (revision: UInt64, parents: [WorkspaceID: WorkspaceID], titles: [WorkspaceID: String])? // `parentTitles(_:)`
    /// Each row's base content, and Rust's fold and machine-mark replies, across layout passes (``RowContentCache``,
    /// ``RustReplyCache``): a relayout for one row remakes only that row and asks Rust only for its list.
    let rowContents = RowContentCache()
    let listRules = RustReplyCache<ListRule, ListReply>()
    let machineMarks = RustReplyCache<RustSidebarModel.MachinesRequest, RustSidebarModel.Machines>()
    /// The latest document projection before user customization. Keeping this source lets a live settings reload restore
    /// sections or rows that were hidden by the previous value.
    @ObservationIgnored private var sourceSections: [SidebarSection]
    // Content updates stay O(changed rows). Apply them to the source only
    // when a structural/configuration change already needs a projection.
    @ObservationIgnored private var sourceRowPatches: [WorkspaceID: SidebarWorkspace] = [:]
    @ObservationIgnored private var isReprojecting = false
    /// The last projection showed the selected workspace only because it is selected: the settings hide it or its
    /// section (`SidebarCustomizationPlanner.Projection.selectionSpared`).
    @ObservationIgnored private var selectionSpared = false
    /// Moves on every write of the rows: a structural set, a fold, and a row patch (`patchWorkspaces`), which
    /// `sectionsRevision` does not count. A reader that saves what the rows show (the sidebar snapshot) compares it
    /// instead of every row.
    @ObservationIgnored public private(set) var contentRevision: UInt64 = 0
    /// Moves on every structural set of `sections`: readers compare it instead
    /// of the rows themselves (one counter, not a deep compare of 1,000 rows).
    @ObservationIgnored public private(set) var sectionsRevision: UInt64 = 0
    /// `sectionsRevision`, read so a tracked reader hears the next structural set.
    public var observedSectionsRevision: UInt64 {
        access(keyPath: \.sections)
        return sectionsRevision
    }
    /// `sectionsRevision` at the last structural set: a group's fold (`setGroupCollapsed`) moves
    /// `sectionsRevision` (caches keyed on it rebuild) but not this, so the sidebar draws a fold by
    /// splicing its rows (`onGroupFolded`) instead of laying the whole list out again.
    @ObservationIgnored public private(set) var structureRevision: UInt64 = 0
    /// `structureRevision`, read so a tracked reader hears the next structural set.
    public var observedStructureRevision: UInt64 {
        access(keyPath: \.sections)
        return structureRevision
    }
    /// On until the home session's owner serves (the app sets it): a structural set keeps the order drawn so far.
    @ObservationIgnored public var holdsLaunchOrder = false {
        didSet { if oldValue != holdsLaunchOrder { holdsLaunchOrder ? startLaunchOrderHold() : endLaunchOrderHold() } }
    }
    /// The structural set that ended the launch order hold, once it moved a row: it shows without motion.
    @ObservationIgnored public internal(set) var releasedLaunchOrderRevision: UInt64?
    /// What the hold keeps (`SidebarModel+LaunchOrder`).
    @ObservationIgnored var launchOrder = LaunchOrderLists()
    /// Where each group sits in `sections` (section, node); prepared with the sections, before a header click.
    @ObservationIgnored private var groupPaths: [GroupID: (section: Int, node: Int)] = [:]
    /// Told each group `setGroupCollapsed` folded or opened (the list splices that group's rows).
    @ObservationIgnored public var onGroupFolded: ((GroupID) -> Void)?

    /// Folds (`collapsed`) or opens group `id` at once, as view state (state-ownership-DESIGN.md): the one group in
    /// place, no structural set, then `onGroupFolded`, so it costs the group's rows. False when no listed group has `id`.
    @discardableResult
    public func setGroupCollapsed(_ id: GroupID, _ collapsed: Bool) -> Bool {
        guard let (s, n) = groupPaths[id], case var .group(group) = storedSections[s].nodes[n] else { return false }
        guard group.isCollapsed != collapsed else { return true }
        group.isCollapsed = collapsed
        revealedMembers[id] = nil
        storedSections[s].nodes[n] = .group(group)
        sectionsRevision &+= 1
        onGroupFolded?(id)
        return true
    }

    /// The section that lists group `id`, using the lookup prepared with the sections.
    func groupSection(_ id: GroupID) -> SidebarSection? {
        groupPaths[id].map { storedSections[$0.section] }
    }
    /// `sectionsRevision` at the user's last keyboard move (never a drop): the next structural set may scroll to the
    /// moved active row; nil, none waits. Others' changes never move the view (DESIGN.md scroll reveal, cx-ml98q).
    @ObservationIgnored public private(set) var userMoveRevision: UInt64?
    /// Rows the selection left that keep drawing: a collapsed group's members, shown agent sessions (``keptStartedRows``).
    @ObservationIgnored var revealedMembers: [GroupID: Set<WorkspaceID>] = [:]
    @ObservationIgnored var lookedStarted: Set<WorkspaceID> = []
    /// The user moved rows: the structural set that shows the move may reveal the active row.
    public func noteUserMove() {
        userMoveRevision = sectionsRevision
        noteUserIntent()
    }
    /// When this app's user last asked for a sidebar change (`noteUserIntent`): only a change
    /// that follows within `userIntentWindow` moves rows on a spring (calm-sidebar-movement).
    @ObservationIgnored var userIntentAt: ContinuousClock.Instant?
    /// The clock `noteUserIntent` reads; tests inject a fixed instant.
    @ObservationIgnored public var userIntentClock: @MainActor () -> ContinuousClock.Instant = { .now }
    /// True once: at the first structural set after the user's move.
    public func takeUserMove() -> Bool {
        guard let mark = userMoveRevision, mark != sectionsRevision else { return false }
        userMoveRevision = nil
        return true
    }
    /// Where each workspace sits in `sections`; rebuilt on the first patch after a set.
    @ObservationIgnored var rowIndex: SidebarRowIndex?
    /// `workspaceOrder` and the `sectionsRevision` it was built at.
    /// `allWorkspaces` and `selectableWorkspaces` and the `contentRevision` they were made at (`SidebarModel+RowLists`).
    @ObservationIgnored var rowListCache: (revision: UInt64, all: [SidebarWorkspace], selectable: [SidebarWorkspace])?
    @ObservationIgnored private var workspaceOrderCache: (revision: UInt64, order: SidebarWorkspaceOrder)?
    /// The order this window lists its workspaces in, with each one's position and neighbours in O(1)
    /// (``SidebarWorkspaceOrder``). Built once per structural change of the rows (a move, a group change, a create
    /// or close), so every reader after it costs no walk of the rows; a row's content patch keeps it.
    public var workspaceOrder: SidebarWorkspaceOrder {
        access(keyPath: \.sections)
        if let cached = workspaceOrderCache, cached.revision == sectionsRevision { return cached.order }
        SidebarPerfCounters.add(.orderBuilds)
        let order = SidebarWorkspaceOrder(storedSections)
        workspaceOrderCache = (sectionsRevision, order)
        return order
    }
    /// `itemOrder` and the inputs it was made from.
    @ObservationIgnored var itemOrderCache: (inputs: SidebarItemOrderInputs, order: SidebarItemOrder)?
    /// The "Done (N)" rows the person opened (`SidebarLayout+DoneFold`), kept here so `itemOrder` numbers what they show.
    @ObservationIgnored var openDoneFolds: Set<SidebarDoneFoldID> = []
    /// The lists whose "Show N more" row the person opened, kept here for the same reason.
    @ObservationIgnored var openShowMore: Set<SidebarDoneFoldID> = []
    /// Told the workspaces `patchWorkspaces` changed in place (the list reconfigures their rows).
    @ObservationIgnored public var onRowsPatched: (([SidebarWorkspace]) -> Void)?
    /// The same row patches with their previous values, for projections that only need to react
    /// when a row crosses one of their states. The list callback above still receives every patch.
    @ObservationIgnored public var onRowsPatchedWithPrevious: (([SidebarNeedsYou.RowPatch]) -> Void)?
    /// The workspace rows as the list draws them, top to bottom (its folder sort and filter applied; empty with no list).
    @ObservationIgnored public var drawnWorkspaceOrder: () -> [WorkspaceID] = { [] }
    /// The pick after the shown workspace closed, for a model alone (the mock, a test): by position among the drawn rows.
    @ObservationIgnored public var closeSuccessor = SidebarCloseSuccessor()
    /// Every workspace a selection can hold, as drawn: the pinned tiles too (`SidebarListView.selectionOrder`).
    @ObservationIgnored public var drawnSelectionOrder: () -> [WorkspaceID] = { [] }
    /// Multi-selection (Cmd/Shift-click). Always contains `activeWorkspaceID` when that is set.
    public var selection: Set<WorkspaceID> = []
    /// Where a Shift range starts: the row last clicked, Cmd-clicked in or moved to without Shift. Shift+Arrow and
    /// Shift-click select from it to the new row, so going back shrinks the range.
    @ObservationIgnored var selectionAnchor: WorkspaceID?
    /// The moving end of a Shift range (the row last Shift-clicked or
    /// Shift-arrowed to): the next Shift+Arrow steps from it, as in Finder.
    @ObservationIgnored var selectionExtent: WorkspaceID?
    /// Every workspace on screen in this window, the shown one too (`sidebar.multiView`): their rows draw a
    /// soft fill under the selection's. The App sets it; empty draws nothing extra.
    public var onScreen: Set<WorkspaceID> = []
    /// The window's one sidebar selection (SIDEBAR-SELECTION-ONE-MODEL): a
    /// top-section item while the window shows its page, else the shown
    /// workspace. The App derives it from the window state; the one
    /// highlight, stepping and numbering read it.
    ///
    /// The focused workspace is always listed (sidebar-focused-visible): a
    /// new workspace selection opens the collapsed sections that hide it
    /// (`expandSections(hiding:)`), and the list scrolls it into view
    /// (`ListViewportChange.settle`). Every selection path (a click, Cmd-P, a link,
    /// the CLI, an agent's focus, a new workspace) sets this one property.
    public var selectedItem: SidebarItem? {
        didSet {
            guard selectedItem != oldValue else { return }
            noteLeft(oldValue)
            if case let .workspace(id)? = selectedItem { expandSections(hiding: id) }
            // A selected row is always visible, even when a settings reload
            // hides its workspace or section. Reproject the current document
            // in the same turn as selection changes, when the change shows or
            // hides a row: never on a click between shown rows.
            if selectionReprojects(to: selectedItem) { reprojectSections() }
        }
    }
    /// The workspace shown in the window: the selection when it is a workspace.
    public var activeWorkspaceID: WorkspaceID? {
        get { if case .workspace(let id)? = selectedItem { id } else { nil } }
        set { selectedItem = newValue.map(SidebarItem.workspace) }
    }
    /// Profiles in order (the bar at the bottom center). The bar hides while there is at most one.
    public var profiles: [SidebarProfile] = []
    /// The profile this window shows.
    public var activeProfileID: ProfileKey?
    /// The section layout to draw (plans/cmux-next/sidebar-sections.md):
    /// the App fills it with the store's document plus pending intents.
    public var layout: SidebarLayoutDocument = .defaults
    /// References hidden from list rows after the document arranges machine and group items.
    @ObservationIgnored public var hiddenItemRefs: Set<LayoutItemRef> = []
    /// How layout items draw, by item id. Built-ins without an entry draw
    /// their own title and symbol.
    public var itemInfo: [LayoutItemID: SidebarItemInfo] = [:]
    /// Client-only items above the top band's sections (the What's New item
    /// after an update). Never in `layout`: they cannot be moved, edited or
    /// hidden, and activate like any item (`SidebarIntent.activateItem`).
    /// An item with an anchor (`SidebarTransientItem.after`) draws right after it instead
    /// (`placingTransientItems`): the Channels entry after Home.
    public var transientTopItems: [SidebarTransientItem] = []
    /// The current profile's avatar: the account item draws it as the
    /// profile control (`resolvedItemInfo`; SIDEBAR-FOOTER-AND-SPACE-MENU amendment 2).
    public var profileAvatar: SidebarAvatar?
    /// Apps whose sections and items draw nothing (installed but hidden or
    /// disabled, D55); the App fills it from its one presence rule
    /// (`AppsService.presence`). The layout keeps their places.
    public var suppressedApps: Set<String> = []
    /// Collapsed titled sections: client view state, saved with the window.
    public var collapsedLayoutSections: Set<LayoutSectionID> = [] {
        didSet { if collapsedLayoutSections != oldValue { onCollapsedLayoutSectionsChange?(collapsedLayoutSections) } }
    }
    /// Told the new set when a layout section collapses or expands (the App saves it).
    @ObservationIgnored public var onCollapsedLayoutSectionsChange: ((Set<LayoutSectionID>) -> Void)?
    /// Collapsed top-level sections (Pinned, a machine): client view state,
    /// never sent to a daemon. `setSections` and the section toggle keep
    /// each section's `isCollapsed` equal to it, so the live remap of the
    /// daemon's rows does not expand a section the user collapsed; the
    /// window's sidebar snapshot saves it for the next launch.
    public var collapsedSections: Set<SectionID> = []
    /// Search field contents. Non-empty text filters rows and disables drag.
    public var filterText = ""
    /// The staged update card above the footer (UPDATE-CARD): set by the App
    /// only while an update is staged or installing; nil shows nothing.
    public var updateCard: SidebarUpdateCard?
    /// The shared notice card (the update status or the "Did you know"
    /// tip), shown only while ``updateCard`` and ``updatedCard`` are nil.
    public var noticeCard: SidebarNoticeCard?
    /// The "cmux Updated!" card (cx-7py7), shown only while ``updateCard`` is nil.
    public var updatedCard: SidebarUpdatedCard?
    /// The Now Playing card (cx-ouoxo), shown only while ``updateCard`` is nil.
    public var nowPlaying: SidebarNowPlaying?
    /// What workspace rows show (`sidebar.workspaceRow.*`).
    public var workspaceRow = WorkspaceRowPreferences.defaults
    /// How rows show their state (`SidebarRowBadgeStyle`); nil follows the Debug setting.
    public var rowBadgeStyle: SidebarRowBadgeStyle?
    /// The workspace list is hidden (`sidebar.showProjects` off).
    public var hidesWorkspaces = false
    /// Draws archived rows dimmed in their place instead of leaving them out (cmux#51635: the sidebar lists none, and
    /// Settings > Sidebar > Archived Workspaces lists them). Only the states playground sets it, to show the look.
    public var listsArchived = false
    /// Folds workspaces marked Done into a "Done (N)" row at the end of their list (``SidebarLayoutOptions/foldsDone``).
    /// Off: a Done workspace keeps its place, as before #23633. Only tests set it.
    public var foldsDone = false
    /// `sidebar.style`: the standard sidebar or the thin rail (plans/cmux-next/minimal-sidebar.md).
    public var style: SidebarLayoutStyle = .standard
    /// The rail's full sidebar is open over the content (`SidebarRailPeek`); window view state.
    public var isRailOpen = false
    /// The hidden sidebar floats over the content at ``width`` (`sidebar.floatOnHover`: the pointer
    /// rested on the window's sidebar edge). Window view state, never saved: the content keeps
    /// its place (``contentInset`` stays 0), and showing the sidebar ends it.
    public var isFloating = false
    /// Expanded rows (`sidebar.density`).
    public var expanded = false
    /// Row badges draw each state apart (`sidebar.detailedStatusIcons`), not Working or Ready only.
    public var detailedStatus = false
    /// Rows show when they last changed (`sidebar.showTimestamps`, off by default).
    public var showsTimestamps = false
    /// Today's changes read as an age (`2h`), not a time (`sidebar.relativeTimestamps`, off by default).
    public var relativeTimestamps = false
    /// Seen, finished agent chats fold behind a "Settled (N)" row (`sidebar.settleFinished`, off by default).
    public var settlesFinished = false
    /// `sidebar.showColors` (off: no workspace or group color) and `workspaceColors.indicatorStyle`.
    public var showsColors = true
    public var colorIndicator: WorkspaceColorIndicatorStyle = .glass
    /// This Mac's rows carry its machine mark too (`sidebar.showLocalMachine`, off by default).
    public var showsLocalMachine = false
    /// What a collapsed group header shows beside its loading spinner (`sidebar.groupHeader.*`,
    /// all off by default; `sidebar.detailedStatusIcons` adds its members' other states).
    public var groupHeaderDetails = GroupHeaderDetails()
    /// `sidebar.groupBy` and Group by Status's folds and held row (`SidebarModel+Grouping`).
    public var grouping = SidebarGrouping()
    /// `sidebar.groupByComputer`: a header per computer; off, one list.
    public var groupsByComputer = SidebarSectionsPreferences.defaults.groupsByComputer
    /// Machine sections list loose workspaces before groups (a daemon-backed
    /// sidebar: cmux-tui keeps no slot for one after a group), so a drag
    /// never offers a slot past the first group.
    @ObservationIgnored public var ungroupedFirst = false
    /// Shown or hidden. Setting it notifies `onPresentationChange`
    /// synchronously, before any animation, so focus can leave a hiding
    /// sidebar in the same turn.
    public var presentation: SidebarPresentation = .shown {
        didSet {
            // Shown, the sidebar has its place beside the content: nothing floats.
            if presentation == .shown, isFloating { isFloating = false }
            if presentation != oldValue { onPresentationChange?(presentation) }
        }
    }
    /// Width when shown, clamped to `widthRange`. Hiding keeps it, so the
    /// sidebar comes back at the user's width.
    public var width: CGFloat = Metrics.sidebarWidth {
        didSet {
            let clamped = min(max(width, widthRange.lowerBound), widthRange.upperBound)
            if clamped != width { width = clamped }
        }
    }

    /// The width the sidebar's titlebar row needs so its controls never overlap: the window's
    /// traffic lights and toolbar band, then the + (`SidebarView.titlebarControlsWidth`, set from
    /// the window's layout). Raising it clamps a narrower `width` at once, so a width saved below
    /// it comes back wide enough (Lawrence 2026-10-30: Forward drew over the + at 160 pt).
    public var titlebarControlsWidth: CGFloat = 0 {
        didSet {
            guard titlebarControlsWidth != oldValue, width < minimumWidth else { return }
            width = minimumWidth
        }
    }

    /// The narrowest the sidebar gets: the `sidebarMinWidth` tunable or what the titlebar row's
    /// controls need, whichever is wider.
    public var minimumWidth: CGFloat { max(Metrics.sidebarMinWidth, titlebarControlsWidth) }

    /// The widths the sidebar may take: from ``minimumWidth`` to the `sidebarMaxWidth` tunable.
    public var widthRange: ClosedRange<CGFloat> { minimumWidth...max(minimumWidth, Metrics.sidebarMaxWidth) }

    /// Receives every intent. When nil, `send` applies intents locally.
    @ObservationIgnored public var onIntent: ((SidebarIntent) -> Void)?
    /// The machines a workspace row's chat can move to (its Move to… targets; none for a row that is no lone chat),
    /// from the App: a drag of that one row may drop on them, which moves the chat (`SidebarChatMove`).
    @ObservationIgnored public var chatMoveTargets: ((WorkspaceID) -> [MachineID])?
    /// A workspace's pin state (nil: a workspace the App does not have, a closed one) and Pin/Unpin Workspace from the App (a row's hover pin); `workspaceSetPinned` runs it in a named direction (a row drawn pinned only unpins).
    @ObservationIgnored public var workspacePin: (isPinned: (WorkspaceID) -> Bool?, toggle: (WorkspaceID) -> Void)?
    @ObservationIgnored public var workspaceSetPinned: ((WorkspaceID, Bool) -> Void)?
    /// The sections another space shows (R99: the page beside the current
    /// one during a horizontal swipe). Read when a swipe reaches that page.
    @ObservationIgnored public var spaceSections: ((ProfileKey) -> [SidebarSection])?
    /// Called on every presentation change (the App moves focus out of a
    /// hiding sidebar and persists the window state).
    @ObservationIgnored public var onPresentationChange: ((SidebarPresentation) -> Void)?

    public init(sections: [SidebarSection] = [], activeWorkspaceID: WorkspaceID? = nil) {
        sourceSections = sections.map { $0.resolvingGroupDepths() }
        storedSections = sourceSections
        groupPaths = Self.groupPaths(in: storedSections)
        collapsedSections = Set(sections.filter(\.isCollapsed).map(\.id))
        self.activeWorkspaceID = activeWorkspaceID
        if let activeWorkspaceID { selection = [activeWorkspaceID] }
    }

    public var isHidden: Bool { presentation == .hidden }

    /// Width the sidebar should occupy for the current presentation.
    public var displayWidth: CGFloat {
        switch presentation {
        case .shown: style == .rail && !isRailOpen ? SidebarRailLayout.Metrics().railWidth : width
        case .hidden: isFloating ? width : 0
        }
    }

    /// How far the content sits from the sidebar's window edge (before the gutter). The rail's
    /// full sidebar opens over the content, so the content keeps the rail's width beside it.
    public var contentInset: CGFloat {
        switch (presentation, style) {
        case (.hidden, _): 0
        case (.shown, .standard): width
        case (.shown, .rail): SidebarRailLayout.Metrics().railWidth
        }
    }

    /// Current filter matches, or nil when not filtering.
    public var filterMatches: Set<WorkspaceID>? { SidebarFilter.matches(filterText, in: sections) }

    public var isFiltering: Bool { filterMatches != nil }

    /// Drag and keyboard reorder are off while the drawn order is not the
    /// model's: filtering, or grouping by folder. On the sidebar document a
    /// drag moves next to the row it is dropped by (an anchor), so it also
    /// works while filtering.
    public var locksReorder: Bool { (isFiltering && docDrag == nil) || grouping.isGrouped }
    /// The sidebar document's drag half (sidebar-v2 S5), set by the App
    /// while the document is active.
    @ObservationIgnored public var docDrag: SidebarDocDrag? {
        didSet { if docDrag != nil { awaitsDocument = false } } // the document is back
    }
    /// The launch's saved sidebar drew the document (`SidebarSnapshot.drawsDocument`) and it is not back yet: the
    /// apps after the list wait for it rather than take the band below, which the list's blocks would take from them
    /// a moment later (the band closed, the list grew, its rows moved: c-9197de7242's launch video, frame 4).
    /// The App clears it when the document is back or the launch ends without it.
    @ObservationIgnored public var awaitsDocument = false {
        didSet { if oldValue != awaitsDocument { onAwaitsDocumentChange?() } }
    }
    /// The sidebar view lays its bands out again when `awaitsDocument` changes.
    @ObservationIgnored public var onAwaitsDocumentChange: (() -> Void)?

    /// The window's view state from its saved sidebar (snapshot-first launch): its collapsed sections, saved only
    /// there, and whether it waits for the document (`awaitsDocument`; not when `documentShown` already).
    package func seedView(from saved: SidebarSnapshot?, documentShown: Bool) {
        collapsedSections = Set((saved?.sidebarSections ?? []).filter(\.isCollapsed).map(\.id))
        awaitsDocument = saved?.drawsDocument == true && !documentShown
    }
    /// The document's group sorts the last `setSections` arranged its groups in.
    @ObservationIgnored private var arrangedSorts: [String: SidebarGroupSort] = [:]
    /// The document's archived items the last `setSections` marked its rows by.
    @ObservationIgnored private var arrangedArchived: Set<String> = []
    /// The document's sections the last `setSections` arranged by: one added with no rows of its own (an app section
    /// the daemon placed) changes no live row, so it makes the arrangement stale by itself.
    @ObservationIgnored private var arrangedSectionIDs: [LayoutSectionID] = []
    /// Settings are part of the projection cache key: a live cmux.json
    /// reload must redraw even when the daemon document and live rows did not
    /// change.
    @ObservationIgnored private var arrangedCustomization = SidebarProjectionCustomization.defaults
    /// Whether the document lists the same sections, each group in the sort, and marks the rows archived, as the
    /// sections were arranged: a section-only, sort-only or archive-only change (an app section placed, Archive
    /// Workspaces Below archives the last rows) leaves the App's live rows as they were, so a pass that would skip
    /// them sets them again when this is false.
    public var arrangementIsCurrent: Bool {
        let shown = docDrag?.document?.shown
        return (shown?.groupSorts ?? [:]) == arrangedSorts && (shown?.archived ?? []) == arrangedArchived
            && (shown?.layout.sections.map(\.id) ?? []) == arrangedSectionIDs
            && arrangedCustomization == sectionCustomization
    }
    /// The favicon at a page icon address, when the App has it (it fetches a missing one); link rows draw it. Set by
    /// the App's bridge from its own favicon store.
    @ObservationIgnored public var itemFavicon: ((String) -> SidebarFavicon?)?
    /// `appearance.agentSignature`: the app's one store of agent dot glyphs, which this window's agent rows read
    /// (``WorkspaceRowView`` takes it on dequeue); nil draws none.
    @ObservationIgnored public var agentSignatures: SidebarAgentSignatures?
    /// Posted when favicons arrived: every list draws its link rows again.
    public static let itemFaviconsChanged = Notification.Name("cmux.sidebar.itemFaviconsChanged")

    /// Workspace `id`'s row, its first listing in visual order: O(1) through `rowIndex` (built once per structural set),
    /// never a walk of every row. A drag reads it each move for the dragged rows and their parents, hover cards and row
    /// menus once per show (`SidebarWorkspaceLookupCostTests`).
    public func workspace(_ id: WorkspaceID) -> SidebarWorkspace? {
        access(keyPath: \.sections)
        guard let path = listedPaths(of: id).first else { return nil }
        let row = SidebarRowIndex.workspace(at: path, in: storedSections)
        return row.id == id ? row : SidebarEdits.workspace(id, in: storedSections) // a stale index: the walk, never a wrong row
    }

    public func group(_ id: GroupID) -> SidebarGroup? {
        access(keyPath: \.sections)
        guard let (s, n) = groupPaths[id], case let .group(group) = storedSections[s].nodes[n] else { return nil }
        return group
    }

    public func section(_ id: SectionID) -> SidebarSection? { sections.first { $0.id == id } }

    /// Selected ids in visual order.
    /// A pinned workspace drawn only as a tile is no section node: such ones come first, in drawn order (#27701).
    /// The listed ones sort by their place in `workspaceOrder` (O(k log k) for k selected), not by a walk of every row.
    public var orderedSelection: [WorkspaceID] {
        let order = workspaceOrder
        let listed = selection.compactMap { id in order.position(of: id).map { ($0, id) } }.sorted { $0.0 < $1.0 }.map(\.1)
        // Every selected row listed: no drawn-order read and no Rust call (the rule's own first answer).
        guard listed.count < selection.count else { return listed }
        return RustSidebarModel.orderedSelection(selection, listed: listed, drawn: drawnSelectionOrder()) ?? listed
    }

    /// What a row verb on `id` (Close, Pin, Duplicate, Move Up/Down, from its menu or a key) acts
    /// on: the whole selection, in row order, when `id` is one of two or more selected rows;
    /// otherwise `id` alone.
    public func actionTargets(for id: WorkspaceID) -> [WorkspaceID] {
        selection.count > 1 && selection.contains(id) ? orderedSelection : [id]
    }

    /// What a close of `id` from its menu or a key closes (``actionTargets(for:)``).
    public func closeTargets(for id: WorkspaceID) -> [WorkspaceID] { actionTargets(for: id) }

    // MARK: Intents

    /// Emits an intent to `onIntent`, or applies it locally when unset.
    public func send(_ intent: SidebarIntent) {
        guard let onIntent else { return apply(intent) }
        // A remote group (`SidebarSection.wrappedAsHostGroup`) is no document group: its daemon takes the machine's.
        let end = { [sections] (machine: MachineID) in sections.first { $0.id == .machine(machine) }?.documentNodeCount ?? 0 }
        if let resolved = intent.resolvingHostGroup(end: end) { onIntent(resolved) }
    }

    /// Applies an intent to local state. Call from `onIntent` for optimistic
    /// updates before the daemon confirms.
    public func apply(_ intent: SidebarIntent) {
        switch intent {
        case let .select(id):
            activeWorkspaceID = id
            selection = [id]
        case .selectTab, .closeTab, .openPort:
            break
        case let .closeGroup(id):
            let ids = group(id)?.workspaces.map(\.id) ?? []
            let oldOrder = allWorkspaces.map(\.id)
            SidebarEdits.apply(intent, to: &sections)
            dropClosed(Set(ids), oldOrder: oldOrder)
        case let .close(ids):
            let oldOrder = allWorkspaces.map(\.id)
            SidebarEdits.apply(intent, to: &sections)
            dropClosed(Set(ids), oldOrder: oldOrder)
        case let .switchProfile(id):
            activeProfileID = id
        case .activateItem, .installUpdate, .downloadUpdate, .setAutomaticUpdates, .openUpdateLink, .openUpdateChanges, .dropOnLayoutSection, .noticeAction, .dismissNotice,
             .openWhatsNew, .dismissUpdated, .nowPlaying, .hideNowPlayingCard, .toggleWorkspaceAudio, .addItems:
            break
        case let .layout(op):
            if case .success(let next) = SidebarLayoutReducer.reduce(layout, op) { layout = next }
        case let .toggleLayoutSection(id):
            if collapsedLayoutSections.remove(id) == nil { collapsedLayoutSections.insert(id) }
        case let .toggleCollapse(.group(id)):
            // View state: one group's rows, no structural set (`setGroupCollapsed`).
            if let collapsed = group(id)?.isCollapsed { setGroupCollapsed(id, !collapsed) }
        case let .toggleCollapse(.section(id)):
            let collapse = !(section(id)?.isCollapsed ?? collapsedSections.contains(id))
            if collapse { collapsedSections.insert(id) } else { collapsedSections.remove(id) }
            setDisplayedSections(Self.folding(sections, collapsedSections))
        case let .reorderProfile(id, index):
            guard let from = profiles.firstIndex(where: { $0.id == id }),
                  let to = ProfileBarLogic.finalIndex(from: from, insertion: index, count: profiles.count) else { return }
            profiles.insert(profiles.remove(at: from), at: to)
        case .newProfile:
            let id = ProfileKey("prof_" + UUID().uuidString.lowercased())
            profiles.append(SidebarProfile(id: id, name: Strings.newProfileName))
            activeProfileID = id
        default:
            SidebarEdits.apply(intent, to: &sections)
        }
    }

    /// Shows `new` (the App's mapping of daemon state) with this window's
    /// collapsed sections applied; assigns only when something changed.
    public func setSections(_ new: [SidebarSection]) {
        sourceSections = new.map { $0.resolvingGroupDepths() }
        sourceRowPatches.removeAll(keepingCapacity: true)
        reprojectSections()
    }

    /// Rebuilds the visible rows from the latest document and current
    /// projection settings without replacing the document source.
    private func reprojectSections() {
        if !sourceRowPatches.isEmpty {
            let index = SidebarRowIndex(sourceSections)
            for row in sourceRowPatches.values {
                for path in index.paths(of: row.id) {
                    let old = SidebarRowIndex.workspace(at: path, in: sourceSections)
                    var copy = row
                    copy.rowState = old.rowState
                    copy.machineID = old.machineID
                    copy.isArchived = old.isArchived
                    copy.isPinnedInGroup = old.isPinnedInGroup
                    SidebarRowIndex.set(copy, at: path, in: &sourceSections)
                }
            }
            sourceRowPatches.removeAll(keepingCapacity: true)
        }
        let new = sourceSections
        SidebarPerfCounters.add(.sectionSets) // each set arranges and compares every row
        SidebarPerfCounters.add(.rowsWalked, new.reduce(0) { $0 + $1.nodes.count })
        // The sidebar document places every item: links in machine lists, Pinned and custom groups in their own list sections.
        let projected = docDrag.flatMap { drag in drag.document?.shown.map { $0.arrange(new, drag: drag) } } ?? new
        let projection = SidebarCustomizationPlanner.apply(projected, customization: sectionCustomization, selected: activeWorkspaceID)
        let shown = projection.sections
        selectionSpared = projection.selectionSpared
        arrangedSorts = docDrag?.document?.shown?.groupSorts ?? [:]
        arrangedArchived = docDrag?.document?.shown?.archived ?? []
        arrangedSectionIDs = docDrag?.document?.shown?.layout.sections.map(\.id) ?? []
        arrangedCustomization = sectionCustomization
        let next = holdingLaunchOrder(Self.folding(Self.hidingItems(hiddenItemRefs, in: shown), collapsedSections).map { $0.resolvingGroupDepths() })
        // How the set differs from the stored sections, found once (each section's changed window): the in-place row
        // write, the loose-row rules and the store all read it, and none compares or hashes the rows again.
        let from = sectionsRevision, pair = RustSidebarSections.Pair(from: storedSections, to: next) // one skeleton per set
        if writesRowsInPlace(pair) { return }
        // A set that only adds one loose workspace row (Cmd-N's stand-in, a scripted create): the list splices that row
        // into the layout it shows (`rowInsertion`, SIDEBAR INSERT 2), no layout of every row.
        let added = filterText.isEmpty ? SidebarSection.looseInsertion(pair) : nil
        // A set that only closes or moves one loose workspace row: the list takes it out (and puts it back) the same way.
        let removal = splicesRemovals && filterText.isEmpty && added == nil ? looseRemoval(pair) : nil
        // A set that adds and closes several loose rows (a batch of sessions started and ended, a row moved to another
        // computer's list): the list takes each out and splices each in the same way (cmuxterm-hq#13493).
        let edits = splicesEdits && filterText.isEmpty && added == nil && removal == nil ? looseEdits(pair) : nil
        setDisplayedSections(next, change: pair) // the store skips an unchanged list
        rowEdits = edits.map { SidebarLooseEdits(from: from, to: sectionsRevision, content: contentRevision, sections: $0) }
        rowInsertion = added.map {
            SidebarRowInsertion(from: from, to: sectionsRevision, content: contentRevision, section: storedSections[$0.section], node: $0.node,
                                before: pair.old[$0.section])
        }
        rowRemoval = removal.map { removal in
            let insertion = removal.insertion.map {
                SidebarRowInsertion(from: from, to: sectionsRevision, content: contentRevision, section: $0.section, node: $0.node, before: $0.before)
            }
            return SidebarRowRemoval(from: from, to: sectionsRevision, content: contentRevision, section: removal.section,
                                     node: removal.node, workspace: removal.workspace, insertion: insertion, before: removal.before)
        }
    }

    /// Applies a derived display update without replacing the unfiltered
    /// document source used by a later settings re-projection.
    func setDisplayedSections(_ next: [SidebarSection], change: RustSidebarSections.Pair? = nil) {
        isReprojecting = true
        defer { isReprojecting = false }
        store(next, change: change)
    }

    /// Whether `sections` list workspace `id` once (a scan that stops at a second listing; no index is built).
    private static func listsOnce(_ id: WorkspaceID, in sections: [SidebarSection]) -> Bool {
        var seen = 0
        for section in sections {
            for node in section.nodes {
                switch node {
                case let .workspace(ws): if ws.id == id { seen += 1 }
                case let .group(group): seen += group.workspaces.lazy.filter { $0.id == id }.count
                case .item: break
                }
                if seen > 1 { return false }
            }
        }
        return seen == 1
    }

    /// The one loose workspace row `next` takes out of the stored sections, or moves, with nothing else changed: the
    /// section the removal leaves, the row's old node index, its workspace, and for a move its section and node in
    /// `next`. Nil for any other change, or for a workspace listed more than once (another listing would take its row).
    private func looseRemoval(_ pair: RustSidebarSections.Pair)
        -> (section: SidebarSection, node: Int, workspace: SidebarWorkspace, before: SidebarSection,
            insertion: (section: SidebarSection, node: Int, before: SidebarSection?)?)? {
        let (old, next) = (pair.old, pair.new)
        // `old` is the stored sections: their row index, when one is built, answers how often they list a workspace.
        let listsOnce = { [rowIndex] (id: WorkspaceID) in rowIndex.map { $0.paths(of: id).count == 1 } ?? Self.listsOnce(id, in: old) }
        if let gone = SidebarSection.looseRemoval(pair), case let .workspace(ws) = old[gone.section].nodes[gone.node],
           listsOnce(ws.id) {
            return (next[gone.section], gone.node, ws, old[gone.section], nil)
        }
        guard let move = SidebarSection.looseMove(pair),
              case let .workspace(ws) = old[move.removal.section].nodes[move.removal.node],
              listsOnce(ws.id) else { return nil }
        // A move to another section adds the row to that section as it was; in its own section, to the removal's.
        let target = move.insertion.section == move.removal.section ? nil : old[move.insertion.section]
        return (move.middle[move.removal.section], move.removal.node, ws, old[move.removal.section],
                (next[move.insertion.section], move.insertion.node, target))
    }

    /// The last structural set when it only added one loose workspace row (`setSections`); the list reads it at the
    /// reload that shows that set (its `to` is the current `sectionsRevision`).
    @ObservationIgnored public private(set) var rowInsertion: SidebarRowInsertion?
    /// The last structural set when it only closed or moved one loose workspace row (`setSections`), read as `rowInsertion`.
    @ObservationIgnored public private(set) var rowRemoval: SidebarRowRemoval?
    /// Off, a close or a move lays the list out in full as before the removal splice (a bench's before numbers).
    @ObservationIgnored var splicesRemovals = true
    /// The last structural set when it only added and closed loose workspace rows, several or across sections
    /// (`setSections`), read as `rowInsertion`.
    @ObservationIgnored public private(set) var rowEdits: SidebarLooseEdits?
    /// Off, a batch of adds and closes lays the list out in full as before the batch splice (a bench's before numbers).
    @ObservationIgnored var splicesEdits = true

    /// The loose rows `next` takes out of the stored sections and adds, per changed section, when nothing else changed
    /// and each such workspace is listed once: taken out where it was listed, added where it was not, or both for a
    /// move to another section. Nil for any other change. A walk of the changed sections' nodes and the row index.
    private func looseEdits(_ pair: RustSidebarSections.Pair) -> [SidebarLooseEdits.Section]? {
        let (old, next) = (pair.old, pair.new)
        guard let edits = SidebarSection.looseEdits(pair) else { return nil }
        var gone: Set<WorkspaceID> = [], added: Set<WorkspaceID> = []
        var sections: [SidebarLooseEdits.Section] = []
        for edit in edits {
            var removed: [SidebarWorkspace] = []
            for k in edit.removed {
                guard case let .workspace(ws) = old[edit.section].nodes[k], listedPaths(of: ws.id).count == 1,
                      gone.insert(ws.id).inserted else { return nil }
                removed.append(ws)
            }
            for k in edit.inserted {
                guard case let .workspace(ws) = next[edit.section].nodes[k], added.insert(ws.id).inserted else { return nil }
            }
            sections.append(SidebarLooseEdits.Section(section: next[edit.section], removedNodes: edit.removed, removed: removed,
                                                    insertedNodes: edit.inserted, before: old[edit.section]))
        }
        // An added workspace is new to the list, or one this set takes out of its other place (a move).
        for id in added where !gone.contains(id) { guard listedPaths(of: id).isEmpty else { return nil } }
        return sections
    }

    /// Writes `next` when it changes only listed rows' content, every row in its place (a create's stand-in row
    /// becoming its workspace's row, SIDEBAR INSERT): in place and told to `onRowsPatched`, as `patchWorkspaces` does,
    /// so the list lays out no row and the cost is the changed rows', never every row's. False, writing nothing, for a
    /// structural change, a filter, a row that moves (`movesRows`) or a workspace listed twice.
    private func writesRowsInPlace(_ pair: RustSidebarSections.Pair) -> Bool {
        let next = pair.new
        guard filterText.isEmpty, let changes = SidebarSection.rowContentChanges(pair) else { return false }
        guard !changes.isEmpty else { return true } // nothing changed
        for change in changes {
            guard listedPaths(of: change.new.id).count == 1, !movesRows(from: change.old, to: change.new),
                  change.path.member == nil || !renamesSoleMember(at: change.path, to: change.new.title) else { return false }
        }
        storedSections = next // the same rows in the same places: `rowIndex` and `groupPaths` hold
        onRowsPatched?(changes.map(\.new))
        if onRowsPatchedWithPrevious != nil { onRowsPatchedWithPrevious?(changes.map { (before: $0.old, after: $0.new) }) }
        return true
    }

    /// Row content of listed workspaces (status, title, unread, progress, icon), written in place with no structural
    /// change, then told to `onRowsPatched`; a row this window does not list is skipped. False, writing nothing, when the
    /// change moves rows (filter, folder buckets, the Done fold when ``foldsDone`` is on, the row limit); the caller then sets the sections.
    public func patchWorkspaces(_ rows: [SidebarWorkspace]) -> Bool {
        guard !rows.isEmpty else { return true }
        if rowIndex == nil { rowIndex = SidebarRowIndex(storedSections) }
        guard let index = rowIndex else { return false }
        // A filter may match or drop a listed row: shown again; a row this window does not list changes nothing.
        guard filterText.isEmpty else {
            guard !rows.contains(where: { !index.paths(of: $0.id).isEmpty }) else { return false }
            for row in rows { sourceRowPatches[row.id] = row }
            return true
        }
        var patched: [SidebarWorkspace] = []
        var previousPatches: [SidebarNeedsYou.RowPatch] = []
        var writes: [(SidebarRowIndex.Path, SidebarWorkspace)] = []
        for var row in rows {
            let paths = index.paths(of: row.id)
            guard let path = paths.first else { continue }
            let old = SidebarRowIndex.workspace(at: path, in: storedSections)
            row.rowState = old.rowState
            row.machineID = old.machineID
            row.isArchived = old.isArchived // the document's, set by `arrange`; the feed does not know it
            row.isPinnedInGroup = old.isPinnedInGroup // the document's too
            guard row != old else { continue }
            guard !movesRows(from: old, to: row) else { return false }
            // A rename into or out of the name of a group it is the one member of changes the group's rows: one row in
            // the header's place, or a header over a member row (`SidebarLayout+SoleMember`).
            // Each listed copy against its own title (a workspace may be listed twice).
            guard !paths.contains(where: { renamesSoleMember(at: $0, to: row.title) }) else { return false }
            for path in paths {
                // Each listed copy keeps its own row state (a saved stale row beside the live one).
                var copy = row
                copy.rowState = SidebarRowIndex.workspace(at: path, in: storedSections).rowState
                writes.append((path, copy))
            }
            patched.append(row)
            if onRowsPatchedWithPrevious != nil { previousPatches.append((before: old, after: row)) }
        }
        for (path, row) in writes { SidebarRowIndex.set(row, at: path, in: &storedSections) }
        for row in rows { sourceRowPatches[row.id] = row }
        if !patched.isEmpty {
            onRowsPatched?(patched)
            if !previousPatches.isEmpty { onRowsPatchedWithPrevious?(previousPatches) }
        }
        return true
    }

    private func renamesSoleMember(at path: SidebarRowIndex.Path, to new: String) -> Bool {
        guard path.member != nil, case let .group(group) = storedSections[path.section].nodes[path.node],
              group.members.count == 1 else { return false }
        let old = SidebarRowIndex.workspace(at: path, in: storedSections).title
        return old != new && SidebarLayout.names(group, old) != SidebarLayout.names(group, new)
    }

    /// Whether these sections list workspace `id`: O(1) through `rowIndex`
    /// (built once per structural set), never a walk of every row.
    public func lists(_ id: WorkspaceID) -> Bool { !listedPaths(of: id).isEmpty }

    /// Whether selecting `item` changes what the customization shows: the old selection was shown only because it was
    /// selected, or the new one is a workspace the settings hide (its own rule, or a hidden section's row, which this
    /// window does not list). O(1): a click between shown rows costs the same at 50 workspaces and 5,000, where it
    /// used to send the whole sidebar through the planner whenever any hide rule was set.
    private func selectionReprojects(to item: SidebarItem?) -> Bool {
        if selectionSpared { return true }
        guard case let .workspace(id)? = item else { return false }
        if sectionCustomization.workspaces[id.rawValue]?.hidden == true { return true }
        return !sectionCustomization.hiddenSections.isEmpty && !lists(id)
    }

    /// Whether `id` sits in a collapsed group: the list draws its row only while it is active or revealed.
    func isInCollapsedGroup(_ id: WorkspaceID) -> Bool { collapsedGroup(of: id) != nil }
    func collapsedGroup(of id: WorkspaceID) -> GroupID? {
        for path in listedPaths(of: id) where path.member != nil {
            if case let .group(group) = storedSections[path.section].nodes[path.node], group.isCollapsed { return group.id }
        }
        return nil
    }

    /// Opens the collapsed sections that hide workspace `id` (a machine or
    /// Pinned section, a document section), so the focused workspace has a
    /// row. A collapsed group stays closed: it draws its active member as its
    /// one row (`SidebarLayout.make`). Called on a selection change only, so
    /// the user can still collapse the section the focused workspace is in.
    func expandSections(hiding id: WorkspaceID) {
        var sectionIDs: Set<SectionID> = [], layoutIDs: Set<LayoutSectionID> = []
        for path in listedPaths(of: id) {
            let section = storedSections[path.section]
            if collapsedSections.contains(section.id) || section.isCollapsed { sectionIDs.insert(section.id) }
            if case let .custom(custom) = section.kind, collapsedLayoutSections.contains(LayoutSectionID(custom.id)) {
                layoutIDs.insert(LayoutSectionID(custom.id))
            }
        }
        if !layoutIDs.isEmpty { collapsedLayoutSections.subtract(layoutIDs) }
        guard !sectionIDs.isEmpty else { return }
        collapsedSections.subtract(sectionIDs)
        setDisplayedSections(Self.folding(sections, collapsedSections))
    }

    /// A membership test for each list that lists `id` (a section's loose rows, or one group's members), O(1) per
    /// test through `rowIndex`: the session tree nests a row only under parents in the same list
    /// (`SidebarLayout.treeChildren`), and a workspace may be listed in more than one.
    func listsHolding(_ id: WorkspaceID) -> [(WorkspaceID) -> Bool] {
        func key(_ path: SidebarRowIndex.Path) -> [Int] { [path.section, path.member == nil ? -1 : path.node] }
        return Set(listedPaths(of: id).map(key)).map { list in
            { [weak self] other in self?.listedPaths(of: other).contains { key($0) == list } ?? false }
        }
    }

    func listedPaths(of id: WorkspaceID) -> [SidebarRowIndex.Path] {
        if rowIndex == nil { rowIndex = SidebarRowIndex(storedSections) }
        return rowIndex?.paths(of: id) ?? []
    }

    /// Clears closed workspaces from the selection and picks a new active one.
    private func dropClosed(_ closed: Set<WorkspaceID>, oldOrder: [WorkspaceID]) {
        let oldActive = activeWorkspaceID
        guard let kept = RustSidebarModel.dropClosed(selection, active: oldActive, closed: closed, successor: nil) else { return }
        selection = kept.selection
        // The shown workspace closed: its successor (picked only then) is shown and is the whole selection.
        guard kept.moved, let oldActive else { return }
        let next = closeSuccessor(shown: oldActive, old: oldOrder, surviving: allWorkspaces.map(\.id), drawn: drawnWorkspaceOrder())
        guard let after = RustSidebarModel.dropClosed(selection, active: oldActive, closed: closed, successor: next) else { return }
        activeWorkspaceID = after.active
        selection = after.selection
    }

    /// Cmd-Opt-Up/Down: move the selection one slot. Returns false at a
    /// boundary or while filtering.
    @discardableResult
    public func moveSelection(_ direction: KeyboardReorder.Direction) -> Bool {
        move(orderedSelection, direction)
    }

    /// Move Up/Down on row `id`: moves ``actionTargets(for:)`` one slot as one block, as
    /// Cmd-Opt-Up/Down does. Returns false at a boundary or while reordering is locked.
    @discardableResult
    public func moveActionTargets(of id: WorkspaceID, _ direction: KeyboardReorder.Direction) -> Bool {
        move(actionTargets(for: id), direction)
    }

    private func move(_ ids: [WorkspaceID], _ direction: KeyboardReorder.Direction) -> Bool {
        guard !locksReorder, !ids.isEmpty else { return false }
        if isFiltering, let docDrag {
            guard docDrag.keyboardMove(ids, up: direction == .up, model: self) else { return false }
            noteUserMove()
            return true
        }
        guard let position = KeyboardReorder.target(moving: ids, direction: direction, in: sections) else { return false }
        noteUserMove()
        send(.reorder(ids, to: position))
        return true
    }

    /// The `sidebar.*` settings that shape the workspace list.
    func applyListPreferences(_ preferences: SidebarSectionsPreferences) {
        workspaceRow = preferences.workspaceRow
        expanded = preferences.density == .expanded
        detailedStatus = preferences.detailedStatusIcons
        (showsTimestamps, relativeTimestamps) = (preferences.showTimestamps, preferences.relativeTimestamps)
        settlesFinished = preferences.settleFinished
        (showsColors, colorIndicator) = (preferences.showColors, preferences.workspaceColorIndicator)
        showsLocalMachine = preferences.showLocalMachine
        groupHeaderDetails = GroupHeaderDetails(memberCount: preferences.groupHeaderMemberCount,
                                                unreadCount: preferences.groupHeaderUnreadCount,
                                                background: preferences.groupHeaderBackground)
        hidesWorkspaces = !preferences.showProjects
        grouping.by = preferences.groupBy
        grouping.folderlessUngrouped = preferences.folderlessUngrouped
        groupsByComputer = preferences.groupsByComputer
        if style != preferences.style { (style, isRailOpen) = (preferences.style, false) }
    }

    /// The list layout's options that come from the model.
    func listOptions() -> SidebarLayoutOptions {
        var o = rowOptions()
        o.activeWorkspaceID = activeWorkspaceID
        // A group opened by a structural set (another client) forgets its revealed members.
        revealedMembers = revealedMembers.filter { group($0.key)?.isCollapsed == true }
        o.revealedWorkspaces = revealedMembers
        o.workspaceRow = workspaceRow
        o.expanded = expanded
        o.detailedStatus = detailedStatus
        o.showsTimestamps = showsTimestamps
        (o.showsColors, o.colorIndicator) = (showsColors, colorIndicator)
        o.flattensMachines = !groupsByComputer
        let listed = sections.compactMap(\.machine)
        if let machines = RustSidebarModel.listMachines(listed, cache: machineMarks, attention: { Strings.attentionStatus($0) != nil },
                                                         groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine) {
            for at in machines.statusLabelsAt where listed.indices.contains(at) {
                o.machineStatusLabels[listed[at].id] = Strings.attentionStatus(listed[at].status)
            }
            o.cloudMachines = Set(machines.cloud.map { MachineID($0) })
            for at in machines.markedAt where listed.indices.contains(at) { o.machines[listed[at].id] = listed[at] }
        }
        // Relative times (`2h`) count from this minute; otherwise the start of today, so options stay equal all day.
        o.relativeTimes = showsTimestamps && relativeTimestamps
        o.now = o.relativeTimes ? Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
            : Calendar.current.startOfDay(for: Date())
        o.hidesWorkspaces = hidesWorkspaces
        if listsArchived { (o.archiveSection, o.foldsArchived) = (false, false) }
        return o
    }

    /// The options that decide which rows the list draws and in what order, without the selection: the list's
    /// layout (`listOptions`) and the Cmd-1…9 order (`itemOrder`) both start from these, so a digit counts the rows drawn.
    func rowOptions() -> SidebarLayoutOptions {
        var o = SidebarLayoutOptions()
        (o.rowContents, o.listRules) = (rowContents, listRules)
        o.filterMatches = filterMatches
        (o.workspacesAsTabs, o.foldsDone, o.rowLimit) = (SidebarTunables.workspacesAsTabsOn, foldsDone, SidebarTunables.rowLimit)
        // Projects and Recents lists a group's first rows and "Show N more", as ChatGPT lists a project's chats.
        if grouping.groupsByRecents && o.rowLimit == 0 { o.rowLimit = SidebarLayout.projectLimit }
        (o.openDoneFolds, o.openShowMore) = (openDoneFolds, openShowMore)
        o.grouping = settledGrouping()
        if settlesFinished { o.settled = settledChats() }
        return o
    }

    // MARK: Presentation

    /// Next (+1) or previous (-1) profile, clamped at the ends. Returns
    /// false when there is none that way.
    @discardableResult
    public func stepProfile(by delta: Int) -> Bool {
        guard let target = ProfileBarLogic.step(from: activeProfileID, by: delta, in: profiles.map(\.id)) else { return false }
        send(.switchProfile(target))
        return true
    }

    /// Toggle Sidebar: fully shown at `width`, or fully hidden. A floating sidebar is hidden, so
    /// the toggle shows it where it is (it stops floating and takes its place beside the content).
    public func toggle() {
        // The rail (`sidebar.style` = rail): the toggle opens the full sidebar over the content and
        // closes it back to the rail (Lawrence 2026-10-21: the full sidebar opens from the toggle, not on hover).
        guard let next = RustSidebarModel.toggle(presentation: presentation, style: style, railOpen: isRailOpen, floating: isFloating)
        else { return }
        // The rail's toggle changes no presentation; `presentation`'s didSet ends a float.
        if next.changed { presentation = next.view.presentation == "hidden" ? .hidden : .shown } else { isRailOpen = next.view.railOpen }
    }

    /// ``toggle()`` timed from this key press or click to the first frame its slide resizes the panes in (`side_open`,
    /// `side_close`; the layout's `ScreenContentView+FrameTiming`). A toggle that moves no pane (a floating sidebar, the
    /// rail's overlay) times nothing: its arm lapses. Measurement only.
    public func toggle(timing: TransitionFrameLog?) {
        if let timing {
            timing.arm(isHidden ? .sideOpen : .sideClose)
            timing.input()
        }
        toggle()
    }
}
