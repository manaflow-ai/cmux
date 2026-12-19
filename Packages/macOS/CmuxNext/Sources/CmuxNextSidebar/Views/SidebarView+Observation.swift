import AppKit
import CmuxNextDesign
import CmuxNextCompat
import Observation
extension SidebarViewComponents {
    // MARK: Observation
    /// Everything the list renders. Emitting a value type lets the list
    /// skip reloads when an unrelated model property changes.
    struct RenderState: Hashable, Sendable {
        /// `SidebarModel.structureRevision`: a structural change, compared
        /// instead of every row (a row content change patches its row; a
        /// group's fold splices its rows through `onGroupFolded`).
        var sectionsRevision: UInt64
        var selection: Set<WorkspaceID>
        var selected: SidebarItem?
        /// `SidebarModel.onScreen` while `sidebar.multiView` is on: a change repaints the rows' fills only.
        var onScreen: Set<WorkspaceID>
        /// Revisions of model collections (`SidebarModel`), compared as `UInt64` instead of deep-comparing documents
        /// and item dictionaries on every workspace switch and agent state tick.
        var profilesRevision: UInt64
        var activeProfile: ProfileKey?
        var filter: String
        var layoutRevision: UInt64
        /// Each band's items and groups in document order (`SidebarDocProjection.bandOrder`): a group moved among a
        /// band's items changes neither `layout` nor the rows, and the blocks are cut by it (`SidebarBandRuns`).
        var bandOrder: [String: [String]]
        var itemInfoRevision: UInt64
        var transientTopItemsRevision: UInt64
        var collapsedSections: Set<LayoutSectionID>
        var look: SectionsLookVariant
        var drawsLines: Bool
        var preferences: SidebarSectionsPreferences
        var suppressedApps: Set<String>
        /// Design tokens (density, overrides, chrome font size). Reading them
        /// inside the tracked closure makes a settings change re-render.
        var metrics: SidebarLayoutMetrics
        var fontSize: CGFloat
        var titlebarHeight: CGFloat
        var cards: SidebarBottomCards
        /// The session tree (`sidebar.sessionTree`): nesting, pull requests, folds (`SidebarSessionTree.shapeRevision`),
        /// and apart from them its agents' states (`statesRevision`). Counters, not the tree's whole-list dictionaries:
        /// a render compares no row (cmuxterm-hq#13493; it compared every session's state and badge on each render).
        var treeShape: UInt64
        var treeStates: UInt64
        /// The drawn lineage (`SidebarSessionTree.parentsRevision`): a restore's arrival shows in one step.
        var treeParents: UInt64
        /// Every row's pull request badge, tree or not (`SidebarSessionTree.pullRequestsRevision`); the render patches
        /// the rows whose badge changed against the badges it drew last (`SidebarView.drawnPullRequests`).
        var pullRequests: UInt64
        /// Whether the drawn tree has any parents (`revealsSelection`: the lineage arriving opens the selection's folds).
        var treeHasParents: Bool
        /// Agent-started rows retained by the current selection while the default hides them. A change here moves rows,
        /// so selection painting cannot leave the previously selected helper visible.
        var treeKeeps: Set<WorkspaceID>
        /// The session tree's chat history: Pinned and Earlier.
        var history: SidebarChatHistoryState?
        /// Workspaces as tabs (`SidebarTunables.workspacesAsTabs`): one-line rows.
        var workspacesAsTabs: Bool
        /// Group by Status (`SidebarTunables.groupByStatus`, Debug, off by default).
        var groupsByStatus: Bool
        /// The row limit (`SidebarTunables.groupRowLimit`): changing it lays the list out again.
        var rowLimit: Int
        /// Where group lines sit (`sidebar.groupLineLayout`): headers reach and lines move, so the list lays out again.
        var groupLineLayout: SidebarGroupLineLayout
        var groupChromeShape: Bool
        /// Whether a joined line runs out of its header's bar (`SidebarGroupLine.joinsBar`, the band header style)
        /// or starts after the cut: its frame moves, so the list lays out again.
        var groupLineJoinsBar: Bool
        /// Whether a group with no color draws its block (`sidebar.noColorGroup` not plain) or nothing: the
        /// group's line view changes kind, so the list lays out again.
        var noColorBlocks: Bool
        /// Where leading glyphs sit in the icon column (`sidebar.leadingColumn`): every row lays out again.
        var leadingColumn: SidebarLeadingColumnLook
        /// What a pinned row with its own icon leads with (`sidebar.pinnedRowLeading`): every row lays out again.
        var pinnedRowLeading: SidebarPinnedRowLeading
        /// How a working + unread row or collapsed group draws (`sidebar.busyUnreadMark`).
        var busyUnreadMark: SidebarBusyUnreadMark
        /// The Sidebar Row Tuner's overrides (`SidebarRowTuning`): a change lays every row out again, live.
        var rowTuning: SidebarRowTuning.Signature
        /// A waiting row's badge or glow (`notifications.attention.mark`) and whether the glow breathes (loops on):
        /// a change draws every row again (WorkspaceRowView+NeedsYouGlow).
        var needsYouMark: AttentionMarkLook
        var animatesLoops: Bool
        /// `appearance.tabShape`: a row's corners (rounded), and whether the selected row runs into the card
        /// (``CornerFlush/sidebarRowFlows``): every row lays out again and reports to the window's chrome.
        var tabShape: TabShape
        var rowFlows: Bool
        struct TitlebarRowTokens: Hashable, Sendable {
            var button, plusInset, bandSide, trafficInset, space1, space2, space3: CGFloat
        }
        struct SwitcherTokens: Hashable, Sendable {
            var slot, diameter, smallIcon, spacing: CGFloat
        }
        struct TopRowTokens: Hashable, Sendable {
            var line: TopRowLineLook, titlebar: TitlebarStyle, tabBar: TabBarPosition
            var gutter, panePadding, tabStripHeight, tabHeight: CGFloat, floatingPanes: Bool
        }
        var titlebarRow: TitlebarRowTokens
        var switcherTokens: SwitcherTokens
        var topRow: TopRowTokens
        /// The theme's header picture (`appearance.sidebarHeader.*`): shown or removed, and the list moves.
        var header: BackdropSelection?
        init(_ model: SidebarModel, _ design: DesignSettings) {
            sectionsRevision = model.observedStructureRevision
            selection = model.selection
            selected = model.selectedItem
            onScreen = SidebarTunables.multiViewOn ? model.onScreen : []
            _ = (model.profiles.count, model.layout.revision, model.itemInfo.count, model.profileAvatar?.name, model.transientTopItems.count)
            profilesRevision = model.modelCaches.profilesRevision
            activeProfile = model.activeProfileID
            filter = model.filterText
            layoutRevision = model.modelCaches.layoutRevision
            bandOrder = model.bandOrders
            itemInfoRevision = model.modelCaches.itemInfoRevision
            transientTopItemsRevision = model.modelCaches.transientTopItemsRevision
            collapsedSections = model.collapsedLayoutSections
            look = SidebarSectionTunables.currentLook
            drawsLines = Borders.drawsLines
            preferences = design.sidebarSections
            suppressedApps = model.suppressedApps
            metrics = .standard
            fontSize = SidebarStyle.titleFont.pointSize
            titlebarHeight = Metrics.titlebarHeight
            cards = SidebarBottomCards(update: model.updateCard, nowPlaying: model.nowPlaying, updated: model.updatedCard, notice: model.noticeCard)
            treeShape = SidebarSessionTree.shared.shapeRevision
            treeStates = SidebarSessionTree.shared.statesRevision
            treeParents = SidebarSessionTree.shared.parentsRevision
            pullRequests = SidebarSessionTree.shared.pullRequestsRevision
            treeHasParents = !(SidebarSessionTree.shared.state?.parents.isEmpty ?? true)
            treeKeeps = SidebarSessionTree.shared.keptStarted(model.keptStartedRows)
            history = SidebarChatHistory.shared.state
            workspacesAsTabs = SidebarTunables.workspacesAsTabsOn
            groupsByStatus = SidebarTunables.groupByStatus.value
            rowLimit = SidebarTunables.rowLimit
            groupLineLayout = SidebarGroupLineLayout.tunable.value
            groupChromeShape = SidebarStyle.groupChromeShape
            groupLineJoinsBar = SidebarGroupLine.joinsBar
            header = design.flourishes.sidebarHeader
            noColorBlocks = SidebarNoColorGroupLook.tunable.value != .plain
            leadingColumn = SidebarLeadingColumnLook.tunable.value
            pinnedRowLeading = SidebarPinnedRowLeading.tunable.value
            busyUnreadMark = SidebarBusyUnreadMark.tunable.value
            rowTuning = SidebarRowTuning.signature
            needsYouMark = design.attention.mark
            animatesLoops = Motion.indicators.animatesLoops
            tabShape = design.tabShape
            rowFlows = CornerFlush.sidebarRowFlows
            titlebarRow = TitlebarRowTokens(button: SidebarStyle.toolbarButtonSize, plusInset: SidebarStyle.titlebarPlusTrailingInset,
                                            bandSide: TitlebarBandButton.side, trafficInset: Metrics.trafficLightInset,
                                            space1: Metrics.space1, space2: Metrics.space2, space3: Metrics.space3)
            switcherTokens = SwitcherTokens(slot: Metrics.roomDotSlot, diameter: Metrics.roomDotDiameter,
                                            smallIcon: Metrics.smallIconSize, spacing: DesignSettings.shared.overrides[.spaceButtonSpacing] ?? 0)
            topRow = TopRowTokens(line: TopRowLineLook.tunable.value, titlebar: DesignSettings.shared.titlebar, tabBar: DesignSettings.shared.tabBarPosition,
                                  gutter: Metrics.mainPaneGutter, panePadding: Metrics.panePadding,
                                  tabStripHeight: Metrics.tabStripHeight, tabHeight: Metrics.tabHeight, floatingPanes: Metrics.floatingPanes)
        }
    }
    /// Whether a render opens the folds above the selection whatever its ancestry did: a new selection, or the
    /// lineage arriving (no parents before, some now: the feed starts after restored windows). Any other change of
    /// `parents` (an agent started or closed elsewhere) forces nothing: `SidebarSelectionTreeReveal` still reveals
    /// when the selected row's own ancestors change, and a fold the person made stays closed.
    static func revealsSelection(selectionChanged: Bool, from old: SidebarSessionTreeState?, to new: SidebarSessionTreeState?) -> Bool {
        revealsSelection(selectionChanged: selectionChanged, hadParents: !(old?.parents.isEmpty ?? true),
                         hasParents: !(new?.parents.isEmpty ?? true))
    }
    /// ``revealsSelection(selectionChanged:from:to:)`` from whether the tree had parents and has them now (`RenderState.treeHasParents`).
    static func revealsSelection(selectionChanged: Bool, hadParents: Bool, hasParents: Bool) -> Bool {
        selectionChanged || (!hadParents && hasParents)
    }

    func observe() {
        let model = model, design = design
        observation = Task { [weak self] in
            // A trigger: `renderNow` draws outside the stream; `render` compares with what it drew.
            for await state in ObservationStream({ ObservationTrigger(RenderState(model, design)) }) { self?.render(state.value) }
        }
    }
    /// Draws the model now, in the caller's turn (SidebarSameTurn); the observation's next, equal state is skipped.
    public func renderNow() { render(RenderState(model, design)) }

    /// The first run of a new window's rows pass is part of the window's making: its rows show in that turn, in one
    /// step with no motion, also while the pointer is over the rows. Before a window's
    /// seed wrote its space, that run was the window's space change, which reloads the list with no condition. The
    /// window's passes call this after that run, one time for a window (`SidebarSameTurn.observe`); each later change
    /// that nobody in this window asked for waits while the pointer is over the rows (`SidebarListView.showModelChange`).
    func showRowsOfTheMaking() {
        renderNow()
        guard list.holdsModelChange else { return }
        list.releaseHeldModelChange()
        if !list.holdsModelChange { SidebarNewRowTimer.shared.drew(model.sections, in: window) }
    }

    /// Draws the model in this turn's frame: the main run loop's block phase, before AppKit's display cycle and the
    /// commit, once however many times the turn asks. An input's turn changes the model and leaves the view work to
    /// the frame that shows it (Cmd-N's row, SWITCH STALL 6); a later `renderNow` in the turn draws it first.
    public func renderInFrame() {
        guard !renderQueued else { return }
        renderQueued = true
        MainRunLoopBlock.perform { [weak self] in
            self?.renderQueued = false
            self?.renderNow()
        }
    }

    /// Draws the model now and scrolls the selection into view, with the header
    /// and list top around it, even when it did not change: Cmd-`n`, Cmd-Ctrl-[ / ]
    /// and the palette pressed again on the item they already selected.
    public func revealSelection() {
        renderNow()
        list.revealSelectionNow()
    }
    func render(_ state: RenderState) {
        guard state != lastState else { return }
        let chromeChanged = lastState?.metrics != state.metrics || lastState?.fontSize != state.fontSize
            || lastState?.titlebarHeight != state.titlebarHeight || lastState?.leadingColumn != state.leadingColumn
            || lastState?.pinnedRowLeading != state.pinnedRowLeading || lastState?.busyUnreadMark != state.busyUnreadMark
            || lastState?.rowTuning != state.rowTuning
            || lastState?.needsYouMark != state.needsYouMark || lastState?.animatesLoops != state.animatesLoops
            || lastState?.tabShape != state.tabShape || lastState?.rowFlows != state.rowFlows
        if lastState?.titlebarRow != state.titlebarRow {
            // The window root sets the reserve from the toolbar band, whose width follows the same tokens.
            window?.contentView?.needsLayout = true
            titlebarReserveChanged()
        }
        if let last = lastState, last.topRow != state.topRow, let window { WindowTitlebar.layOutTopRowAgain(in: window) }
        let itemInfoChanged = lastState?.itemInfoRevision != state.itemInfoRevision
        let profileChanged = lastState?.activeProfile != state.activeProfile
        let profilesChanged = lastState?.profilesRevision != state.profilesRevision || profileChanged
            || lastState?.layoutRevision != state.layoutRevision || lastState?.bandOrder != state.bandOrder || itemInfoChanged
            || lastState?.transientTopItemsRevision != state.transientTopItemsRevision
            || lastState?.collapsedSections != state.collapsedSections || lastState?.look != state.look
            || lastState?.drawsLines != state.drawsLines || lastState?.preferences != state.preferences || lastState?.suppressedApps != state.suppressedApps
        let selectionChanged = lastState?.selection != state.selection || lastState?.selected != state.selected
        // The agents' states alone draw only in a folded parent's roll-up (`SidebarLayout.treeRows`), and in the tray.
        let tree = SidebarSessionTree.shared
        let treeChanged = lastState?.treeShape != state.treeShape
            || lastState?.treeStates != state.treeStates && tree.state != nil && !tree.collapsed.isEmpty
        let treeSelectionChanged = lastState?.treeKeeps != state.treeKeeps
        let rowsChanged = lastState?.sectionsRevision != state.sectionsRevision || lastState?.filter != state.filter || chromeChanged || profileChanged
            || state.preferences.changesList(from: lastState?.preferences) || treeChanged || treeSelectionChanged
            || lastState?.history != state.history
            || lastState?.workspacesAsTabs != state.workspacesAsTabs
            || lastState?.groupsByStatus != state.groupsByStatus
            || lastState?.rowLimit != state.rowLimit || lastState?.groupLineLayout != state.groupLineLayout
            || lastState?.groupChromeShape != state.groupChromeShape
            || lastState?.groupLineJoinsBar != state.groupLineJoinsBar || lastState?.noColorBlocks != state.noColorBlocks
        let listChanged = rowsChanged || selectionChanged
        let previous = lastState == nil ? nil : lastSections
        // A restore's arrival never moves rows on a spring, even right after a click or key (the user-intent window):
        // the lineage acpmux's lanes bring (rows nest under the sessions that started them) and the order the launch
        // hold lets go (`SidebarModel.releasedLaunchOrderRevision`). Leo, 2026-11-22, after a relaunch: "the sidebar
        // re-rendered/re-ordered with some animations".
        let arrives = Self.isRestoreArrival(from: lastState, to: state, released: model.releasedLaunchOrderRevision)
        model.applyListPreferences(state.preferences)
        model.groupByStatus(state.groupsByStatus)
        // Resolve the selected row's ancestors in its newly drawn lists. A drag or regrouping can
        // change those ancestors without changing either the selection or the daemon's parent map.
        selectionTreeReveal.update(selection: state.selection, model: model, tree: .shared,
                                   force: Self.revealsSelection(selectionChanged: selectionChanged, hadParents: lastState?.treeHasParents ?? false,
                                                                hasParents: state.treeHasParents))
        // Minimal mode or an item's control changed: show or hide the chosen bands now.
        // Minimal Mode or controls on hover too (``SidebarSectionsPreferences/hidesControlsUntilHover``): its
        // controls fade to the new rule.
        if lastState?.preferences.minimalMode != state.preferences.minimalMode || itemInfoChanged
            || lastState?.preferences.hidesControlsUntilHover != state.preferences.hidesControlsUntilHover
            || lastState?.preferences.minimal != state.preferences.minimal {
            setChromeRevealed(isChromeRevealed)
        }
        // A selected top item (a workspace's tile, a band item) repaints only itself and the one before it;
        // before any reload below, so a block it configures draws the new selection.
        if lastState?.selected != state.selected || lastState?.selection != state.selection { showActiveTopItem() }
        // A document change (a drop) moves the list's rows and its blocks together: the blocks update now, not at
        // the next layout pass, so the list reloads once with both (ptr8: a settle on the rows alone showed the
        // stale blocks for a frame: the dragged tile back in Pinned, the rows bumped, the card aimed 24 pt off).
        if listChanged, profilesChanged, !profileChanged, model.docDrag != nil, list.settling != nil || list.landing != nil { updateBands(reloadsList: false) }
        // A space switch too: the new space's blocks (its Home, its pinned workspaces) come with its rows. At the
        // next layout pass they were a second change of the list: a second full layout that moved every row on a
        // spring after a click, or one that waited for the pointer to leave the rows after a key.
        if lastState != nil, profileChanged, model.docDrag != nil { updateBands(reloadsList: false) }
        // A band's runs are cut where the list's groups sit (`SidebarBandRuns`): a group that starts or stops listing
        // rows here cuts them again, with the rows.
        if rowsChanged, model.docDrag != nil, let blocks = list.givenBlocks, !(state.bandOrder.isEmpty && blocks.bands.isEmpty),
           !blocks.cutIsCurrent(orders: state.bandOrder, groups: model.bandGroups) { updateBands(reloadsList: false) }
        if listChanged {
            if profileChanged {
                showSpace(leaving: lastState?.activeProfile, entering: state.activeProfile)
                // A window's first draw (its seed wrote its space) lists a create's row as the reload below does: the row's measure ends here.
                if lastState == nil { SidebarNewRowTimer.shared.drew(model.sections, in: window) }
            } else if selectionChanged, rowsChanged, !treeSelectionChanged, !model.followsUserIntent, list.showsSelectionRow,
                      list.patchSelection(from: lastState?.selected, oldSelection: lastState?.selection ?? []) {
                // A click moves no row (Leo 2026-10-20): it draws its selection, and rows that changed with it
                // wait under the pointer like any change nobody asked for.
                if list.showModelChange(animates: false) { SidebarNewRowTimer.shared.drew(model.sections, in: window) }
            } else if selectionChanged, rowsChanged || !list.patchSelection(from: lastState?.selected, oldSelection: lastState?.selection ?? []) {
                // A new selection shows now, wherever the pointer is (it is the user's, or asks to be seen).
                list.reload(animated: !arrives && Self.animatesReload(from: previous, to: model.sections) && model.followsUserIntent, fromModel: true)
                if rowsChanged { SidebarNewRowTimer.shared.drew(model.sections, in: window) }
            } else if rowsChanged {
                // Only a change the user asked for moves rows; others show in place, after the pointer leaves (calm-sidebar-movement).
                if list.showModelChange(animates: !arrives && Self.animatesReload(from: previous, to: model.sections)) {
                    SidebarNewRowTimer.shared.drew(model.sections, in: window)
                }
            }
            lastSections = model.sections
        }
        // A badge change (a pull request read landed) patches the rows whose badge changed, as a status does; the list
        // is laid out again only when one's height changes (it laid out all 500 rows per answer: sidebar-lag-DESIGN.md).
        if lastState?.pullRequests != state.pullRequests {
            let (drawn, badges) = (drawnPullRequests, tree.pullRequests)
            if lastState != nil, !listChanged {
                let ids = Set(drawn.keys).union(badges.keys).filter { drawn[$0] != badges[$0] }
                let rows = ids.compactMap { list.workspaces[$0] }
                if !rows.isEmpty { list.patchRows(rows) }
            }
            drawnPullRequests = badges
        }
        if lastState?.onScreen != state.onScreen { list.syncRowStates() }
        // A built-in listed as a row (the Chief in a group) draws its info there: its status or unread change reloads nothing.
        if itemInfoChanged {
            let currentInfo = model.resolvedItemInfo
            if lastState != nil { list.patchItemInfo(from: drawnItemInfo, to: currentInfo) }
            drawnItemInfo = currentInfo
        }
        // The tray reads `sidebar.sessionTree` too (`SidebarNeedsYou.trayTree`): with nesting drawing the tree, turning it on moves no counter.
        if listChanged || lastState?.treeShape != state.treeShape || lastState?.treeStates != state.treeStates
            || lastState?.preferences.sessionTree != state.preferences.sessionTree { refreshNeedsYou() }
        if lastState?.cards != state.cards { cardSlot.show(state.cards); needsLayout = true }
        if lastState?.header != state.header { showHeaderArt(state.header) }
        if chromeChanged || profilesChanged || lastState?.switcherTokens != state.switcherTokens { bandsDirty = true; needsLayout = true }
        lastState = state
    }
    /// Whether the change from `old` to `new` is a restore's arrival, which shows in one step: the drawn lineage changed
    /// (only acpmux's lanes and the saved lineage write it, never a gesture here), or `new` shows the structural set
    /// that ended the launch order hold (`released`).
    static func isRestoreArrival(from old: RenderState?, to new: RenderState, released: UInt64?) -> Bool {
        guard let old else { return false }
        return old.treeParents != new.treeParents || (released != nil && released == new.sectionsRevision && old.sectionsRevision != new.sectionsRevision)
    }

    /// Whether a sections change animates its rows. Provisional rows swap in place.
    static func animatesReload(from old: [SidebarSection]?, to new: [SidebarSection]) -> Bool {
        !new.contains(where: \.hasProvisionalRows) && !(old ?? []).contains(where: \.hasProvisionalRows)
    }
}

/// Remembers only the selected rows' drawn ancestry. Fold changes do not change it, so an explicit
/// fold stays closed; moving a selected row under another list's ancestors reveals it there.
@MainActor
struct SidebarSelectionTreeReveal {
    private var ancestors: [WorkspaceID: Set<[WorkspaceID]>] = [:]

    mutating func update(selection: Set<WorkspaceID>, model: SidebarModel, tree: SidebarSessionTree, force: Bool) {
        // No lineage, nothing nests: no fold hides the selection, and `listsHolding` would rebuild the model's row
        // index (O(rows)) after every structural change for nothing. Remembering nothing reveals once lineage arrives.
        guard let state = tree.state, !state.parents.isEmpty else { ancestors = [:]; return }
        var next: [WorkspaceID: Set<[WorkspaceID]>] = [:]
        for id in selection {
            let lists = model.listsHolding(id)
            let paths = Set(lists.map { state.drawnAncestors(of: id, inList: $0) })
            next[id] = paths
            if force || ancestors[id] != paths { tree.reveal(id, lists: lists) }
        }
        ancestors = next
    }
}
