import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextSidebarActions
import Observation

/// Feeds one window's sidebar from the daemon store and turns sidebar
/// intents into daemon commands (SidebarBridge+Intents). Selection is
/// client-local: it only changes which workspace this window shows.
final class SidebarBridge {
    let model = SidebarCollapsedSections(defaults: .standard).restoring(SidebarModel()); let machineSections = SidebarMachineSections()
    let container: SidebarContainerView
    unowned let services: AppServices
    /// Weak: a daemon command's `Task` can outlive the window.
    weak var state: WindowState?
    /// The rows and selection observations, also run in the turn the window shows a workspace.
    private(set) lazy var sameTurn = SidebarSameTurn(view: container.sidebarView)
    private var widthObservation: Task<Void, Never>?
    /// Item presentation for sidebar sections (SidebarBridge+Sections): its pass and the task that follows changes.
    var sectionsPass: SidebarSectionsPass?
    /// The window's app sections (no All chats: it is on the New Tab page, cx-n0i9).
    private var appSections: SidebarAppSections?
    var cardsObservation: Task<Void, Never>?
    /// True once the sidebar shows real content: saved rows, the first
    /// live rows, or a settled empty or unavailable state, which marks the
    /// sidebar region ready for `LaunchReveal`.
    private(set) var isReadyForReveal = false
    /// The window's saved rows, shown until live data replaces them.
    private var seed = SidebarSeed()
    /// The one writer of the rows: live rows plus pending edits (cx-odqn).
    lazy var rows = SidebarRows(model: model, document: { [weak services] in services?.sidebarDoc.store })
    lazy var selectionHold = SidebarSelectionHold(model: model)
    /// The saved space bar, shown until the local daemon reports its spaces.
    private var seededProfiles: (profiles: [SidebarProfile], active: SidebarProfileKey?)?
    /// Saves what the sidebar shows (`SidebarSnapshotStore`).
    private var snapshotRecorder = SidebarSnapshotRecorder()
    /// Organization intents waiting for the home session's personal state.
    let organizationQueue = SidebarOrganizationQueue()
    /// Group name editors waiting for their group, and groups made empty (cx-rcby).
    let groupEditor = PersonalGroupEditorState()
    /// Rows of the spaces beside the current one, for swipe pages (R99).
    let spaceCache = SpaceSectionsCache()
    /// Each row's content, observed per row: a status change patches one row, not the sidebar (rows lane). Its flushes
    /// run on the display frame (one commit with the scroll update); it keeps the rows of the window's other spaces.
    let rowFeed: SidebarRowFeed
    let faceBuffers = SidebarFaceBatch() // the face rules' buffers its passes and band items reuse (`sections(faces:)`)

    static func driveMenuItem(_ services: AppServices) -> (CmuxNextSidebar.WorkspaceID, SidebarDriveCommand, String) -> NSMenuItem? { // the agent's terminals from its tab's daemon
        SidebarDriveMenuItems(registry: services.registry) { [weak services] tab in services?.machines.daemons.lazy.compactMap { $0.store.tab(id: tab.rawValue) }.first.map { [$0.terminalID?.rawValue, $0.terminalResourceID?.rawValue].compactMap(\.self) } ?? [] }.menuItem
    }

    init(services: AppServices, state: WindowState) {
        self.services = services
        self.state = state
        let frames = FrameBatcher(owner: "SidebarRows") // `state.id` is read on each call: the launch window adopts a saved id
        rowFeed = SidebarRowFeed(schedule: { frames.scheduleFrame($0) }, keeps: { [weak services, weak state] id in state.map { services?.windows.registry.value.lists(id.rawValue, in: $0.id) == true } ?? false })
        container = SidebarContainerView(model: model)
        model.onIntent = { [weak self] intent in self?.handle(intent) }
        model.chatMoveTargets = { [weak self] id in self.map { ChatMoveDrop(host: $0.services).targets(of: id) } ?? [] }
        // Link rows draw the favicon at their item's icon address, from this app's favicons.
        model.itemFavicon = { [weak services] in services?.favicons.image(for: $0, profile: .default).map { SidebarFavicon($0.cgImage) } }
        // Loose rows come before every group unless the home session places
        // groups among them (`personal-mixed-order-v1`); refreshed on show.
        model.ungroupedFirst = !services.machines.local.store.supportsPersonalMixedOrder
        // Synchronous, before the hide animation starts: focus leaves the
        // sidebar in the same turn (plans/cmux-next/focus.md).
        model.onPresentationChange = { [weak state] presentation in
            state?.focus.send(.sidebarVisibility(hidden: presentation == .hidden))
        }
        container.sidebarView.contextMenuProvider = { [weak self] target in self?.contextMenu(for: target) }
        container.sidebarView.driveMenuItem = Self.driveMenuItem(services)
        groupFlow.wireEditor()
        SidebarWorkspacePins.wire(self)
        model.agentSignatures = services.agentSignatures
        // An item dropped beside the sidebar comes off it, as Remove from Sidebar does (Leo 2026-10-21, 2026-11-22; `LayoutItem.comesOffOnDragOut`).
        container.sidebarView.removesOnDragOut = { [weak model] id in (model?.layout.item(LayoutItemID(id)) ?? model?.listedItem(LayoutItemID(id)))?.comesOffOnDragOut == true }
        container.sidebarView.onDragOutRemove = { [weak services] id in
            _ = services?.registry.perform("sidebar.item.removeEverywhere", invocation: ActionInvocation(target: ActionTargetRef(kind: .sidebarItem, id: id), origin: .user))
        }
        container.sidebarView.onHoverTab = { [weak self] tab in // the row likely opened next: the agent chat on screen or the New Tab spare reads its chat ahead (HQ#5914), this Mac's chats only
            guard let self, let window = self.state.flatMap({ self.services.windows.controller(for: $0.id) }) else { return }; window.prewarm.noteSidebarTab(tab?.rawValue) // a terminal's attach ahead
            guard let shown = window.focusedPane?.stripModel.selectedID else { return }; let tabs = self.services.agentTabs
            AgentPaneView.hoverReader(shown: tabs.existingView(shown.rawValue), spare: self.services.newTabSpares.spares.first)?.forwardHover(tab.flatMap { tabs.existingView($0.rawValue) == nil && tabs.daemonForTab($0.rawValue)?.isLocal == true ? tabs.session(of: $0.rawValue) : nil })
        }
        // The pages a row's click would show wake once the pointer rests on it (plans/cmux-next/hover-preload-DESIGN.md).
        container.sidebarView.onHoverWorkspace = { [weak self] id in
            guard let self, let window = self.state?.id else { return }
            self.services.cache.hibernation?.noteWorkspaceHover(id?.rawValue, window: window); self.services.windows.controller(for: window)?.prewarm.noteRow(id?.rawValue) // and its view, terminals, chats
        }
        container.sidebarView.resourceSource = services.resources
        container.sidebarView.hoverCards = services.hoverCards
        container.sidebarView.customization = services.sidebarCustomization
        // The workspace card's history (u3320), read from the workspace's daemon and the acpmux
        // mirror when a card opens.
        let timelines = WorkspaceTimelineReader(turns: AgentTurnStateStore.shared)
        container.sidebarView.timelineSource = { [weak services] id, limit in
            guard let found = services?.machines.workspace(id: id.rawValue) else { return [] }
            return timelines.entries(found.0, agents: found.1.store.agents, limit: limit)
        }
        container.sidebarView.tabPictures = { [weak services] in await services?.previews.previewImage(for: .init($0.rawValue), maxPixelSize: $1, prompts: true) }; container.sidebarView.tabPicturesRefreshInterval = PanePictures.isEnabled ? .seconds(1) : .seconds(3)  // #51768
        // The React update surfaces: the staged card's highlights popover and the Updated card (cx-urd.61.2).
        container.sidebarView.updateSurfaces = UpdateSurfaceIslands(services: services)
        appSections?.releaseAll()
        let sections = SidebarAppSections(client: services.apps.client, isPresented: { [weak apps = services.apps] in apps?.client.presence.isPresented($0) == true }, team: { [weak services] in services?.cloudTeam.makeSectionView() })
        appSections = sections
        container.sidebarView.appSections = sections
        // Return or Escape in the inline rename field gives the keyboard
        // back to the focused content (plans/cmux-next/focus.md R8).
        container.sidebarView.onRenameEnded = { [weak state] byKeyboard in
            guard byKeyboard, let focus = state?.focus else { return }
            focus.send(.focusTarget(.content, source: .keyboard))
        }
        seedFromSnapshot(state)
        machineSections.bind(host: services.hostsSidebar, visible: { [weak state] in state?.sidebarHidden == false },
            socketPath: QuitAgents.environment(services)?.socketPath ?? services.agentLanes.socketPath,
            displayName: { [weak services] peer in services?.machines.machineName(peer: peer) },
            open: { [weak services] lane in guard let services else { return }; SidebarPriorityFeed.open(lane, services: services) })
        // Clear until real content (`markReadyForReveal`, or the deadline); a no-op once it is ready.
        services.launchReveal.hold(container, until: .sidebar)
        observe()
        observeSections()
        observeCards()
    }

    func teardown() {
        sameTurn.cancel()
        rowFeed.reset()
        widthObservation?.cancel()
        sectionsPass?.cancel()
        appSections?.releaseAll()
        cardsObservation?.cancel()
        machineSections.stop()
        container.sidebarView.tearDownSpaceWindowMarks() // a retained closed window keeps its views (#38333 review)
        container.sidebarView.updateSurfaces = nil // the update surface pages cancel their subscriptions (cx-urd.61.2)
    }

    private func observe() {
        let machines = services.machines
        let registry = services.windows.registry
        let layout = services.sidebarLayout
        let agentTabs = services.agentTabs
        let notifications = services.notifications
        let creations = services.cloud.creations
        let services = services
        guard let windowState = state else { return }
        // Decorations go on after the feed: the pass names rows by stub (no title yet), and a patched row is undecorated.
        let feed = rowFeed, customization = services.sidebarCustomization, faces = faceBuffers, decor = SidebarDecorationCache()
        feed.onChange = { [weak self] changed in
            let decorations = customization.rowDecorations
            self?.rows.patch(changed.map { $0.decorated(by: decorations) })
        }
        // `state.id` is read inside: the launch window adopts a saved id.
        // The layout too: removing the Home item lists the home workspace.
        // And the New Tab pages (a chat lists as a chat) and the muted set.
        // The spaces and the current space come from the same observation
        // as the rows (cx-5k3r): a space switch reaches the sidebar as one
        // change (new space and its rows together).
        // The band's layout comes with the rows it projects too (cx-odqn): a pinned workspace leaves the list in the turn it joins the band.
        sameTurn.observe(listsRows: true, showsFirstRunAtOnce: seededProfiles == nil, prepare: { tracked in feed.refreshRemoteSections(passTracked: tracked) }, {
            // Each listed Chief's face read once per pass (its picture is a rules call): a row's avatar is a lookup.
            let (listed, launching, failed) = Self.passSections(services, window: windowState, feed: feed, faces: faces, rows: feed.laneRowSource(chiefAvatar: { [listedFaces = services.home.chiefFaces] in SidebarChiefAvatar(home: listedFaces[$0]) }), remote: .init(feed: feed, context: services.home.chiefFaces))
            // Not the creates' rows (PendingWorkspaceRows): they draw from the press (its redraws below), and a walk reads them as it shows.
            return ((PendingWorkspaceRows.shared.listing(listed, in: windowState.id, machines: machines, doc: services.sidebarDoc), services.sidebarCustomization.versionedRowDecorations,
                     services.sidebarDoc.store?.shownChanges, services.settings?.snapshot.sidebarSections.projection ?? .defaults), launching, failed, SidebarSpaceBar.profiles(machines.local, window: windowState.id, windows: services.windows), SidebarProfileKey(windowState.profileID.rawValue),
                    SidebarRows.visibleLayout(services, window: windowState))
        }) { [weak self] value in
            let ((sections, decorations, shownAt, projection), launching, failed, profiles, active, shown) = value
            guard let self else { return }
            self.model.sectionCustomization = projection
            self.showProfiles(profiles, active: active, launching: launching)
            let creating = PendingWorkspaceRows.shared.rows(in: windowState.id).filter { row in
                windowState.onboardingVisibleWorkspaceIDs.map { $0.contains(row.id) } ?? true
            }
            BenchSpans.measure("sidebar.pass") { self.show(decor.decorated(feed.fill(sections), decorations.0, version: decorations.1), shownAt: shownAt, layout: shown, launching: launching, failed: failed,
                                                           creating: creating) }
            // A grouped create this pass listed loose (and left out) joins its group now: the document's move draws it
            // there on the next pass, its first frame.
            for (id, group) in PendingWorkspaceRows.shared.groupJoins.takeDue(in: windowState.id) {
                AgentSessionWorkspace.join(id, group: group, sidebar: self)
            }
            services.windows.retryDeferredPlacements() // before pending stand-ins are forgotten
            // A workspace the window lists shows its own row from here on (cx-9a7wx). No create waits: no walk of every row.
            guard !PendingWorkspaceRows.shared.rows.isEmpty else { return }
            PendingWorkspaceRows.shared.forget(in: windowState.id, listed: SidebarRowSection.listed(PendingWorkspaceRows.shared.watchedIDs, in: sections),
                                               held: { machines.workspace(id: $0) != nil }) { id in
                if let owner = registry.value.owner(of: id), owner != windowState.id, !registry.value.isGuest(id, in: windowState.id) { return true }
                guard let workspace = WindowProfiles.qualified(id, machines: machines), let membership = WindowProfiles.membership(machines) else { return false }
                return PendingWorkspaceRows.shared.unpinned.contains(id) ? !membership.contains(workspace, in: windowState.profileID) : membership.pinned(workspace).map { $0 != windowState.profileID } ?? false // unpinned: its space no longer lists it
            }
        }
        PendingWorkspaceRows.shared.redraws.add(self) { [weak self] in
            guard let self, let id = self.state?.id else { return }
            let creating = PendingWorkspaceRows.shared.rows(in: id).filter { row in
                self.state?.onboardingVisibleWorkspaceIDs.map { $0.contains(row.id) } ?? true
            }
            BenchSpans.measure("sidebar.pendingRow.show") { self.rows.show(creating: (creating, NewWorkspacePlacements.home(services.machines))) }
            self.selectionHold.flush() // a selection waiting on the new row takes it in this turn, as `show` does
            BenchSpans.measure("sidebar.pendingRow.render") { self.container.sidebarView.renderInFrame() } // the model changed in this turn; the list draws the row in its frame
        }
        // A chat moving to another machine: its row there, saying the step (``ChatMoves``); a row it shares stays put.
        sameTurn.observe({ services.cloud.chatMoves.all.values.compactMap { move in
            move.workspace.map { SidebarChatMove(workspace: WorkspaceID($0), machine: move.travels ? move.machine.map(MachineID.init) : nil, line: move.line, fraction: move.fraction) }
        }.sorted { $0.workspace.rawValue < $1.workspace.rawValue } }) { [weak self] moves in
            self?.rows.chatMoves = moves
            self?.container.sidebarView.renderInFrame()
        }
        // R99: the rows of another space, for the page beside the current one during a swipe.
        model.spaceSections = { [weak windowState, spaceCache] key in
            guard let windowState else { return [] }
            return spaceCache.sections(for: key) {
                Self.sections(machines, doc: services.sidebarDoc, members: registry.members(of: windowState.id), profile: ProfileID(rawValue: key.rawValue),
                              hidesHome: layout.document.hidesHome, selection: windowState.selection,
                              newTabPages: Self.newTabPages(agentTabs, in: machines.local.store), muted: notifications.preferences.mutedWorkspaces,
                              top: SidebarTopProjection.make(layout, machines: machines, room: key.rawValue), pageFace: services.sidebarPageFace,
                              tabTitle: Self.tabTitle(services), harnessIcons: { [weak services] in services?.harnessIconLookup ?? .none })
            }
        }
        let state = windowState, model = model
        widthObservation = Task { [weak self] in
            for await (width, presentation) in ObservationStream({ (model.width, model.presentation) }) {
                guard let self else { return }
                state.sidebarWidth = Double(width)
                state.sidebarHidden = presentation == .hidden
                self.services.windows.recordSaver.stateDidChange(state)
            }
        }
        // One selection: the shown page's top item, else the shown workspace.
        sameTurn.observe({ SidebarNavigation.selectedItem(page: state.page, workspace: state.workspaceID,
                                                          creationRow: state.cloudCreation.flatMap { creations.creation($0)?.rowID },
                                                          layout: SidebarRows.visibleLayout(layout.document), room: state.profileID.rawValue,
                                                          refs: WorkspaceLayoutRefs(machines: machines), home: services.home.dockedHomeID(in: state),
                                                          channels: services.home.dockShowsChannels) }) { [weak self] selected in
            self?.selectionHold.offer(selected) // a new workspace's waits for its row (cx-8g3sn)
        }
    }

    // MARK: Snapshot-first launch

    /// Draws the window's saved sidebar (`SidebarSnapshotStore`) before the
    /// window is presented, so its first frame has rows: its own saved
    /// rows, or for the window a launch opens before it knows the saved
    /// window ids, the most recently used window's. Loading sections with
    /// nothing saved show placeholder rows.
    private func seedFromSnapshot(_ state: WindowState) {
        let windows = services.windows
        let isLaunchWindow = windows.controllers.isEmpty && windows.restoresSession(state.id)
        let saved = services.sidebarSnapshots.launchDocument.snapshot(for: state.id, fallback: isLaunchWindow)
        seed = SidebarSeed(sections: saved?.sidebarSections ?? [], grace: seed.grace.rerunning(sameTurn), connecting: seed.connecting.rerunning(sameTurn))
        model.seedView(from: saved, documentShown: services.sidebarDoc.drag(room: state.profileID.rawValue) != nil)
        let savedSpaces = saved.flatMap { $0.profiles.isEmpty ? nil : $0 }
        if let savedSpaces { seededProfiles = (savedSpaces.sidebarProfiles, savedSpaces.sidebarActiveProfileID) }
        // No saved spaces (each new window): the store's, by the rows pass's own function, so the first frame has the space bar. Not `seededProfiles`: the pass keeps those while a launch lists none.
        model.profiles = savedSpaces?.sidebarProfiles ?? SidebarSpaceBar.profiles(services.machines.local, window: state.id, windows: windows)
        model.activeProfileID = savedSpaces == nil ? SidebarProfileKey(state.profileID.rawValue) : savedSpaces?.sidebarActiveProfileID
        let shownAt = services.sidebarDoc.store?.shownChanges
        let (sections, launching, failed) = Self.passSections(services, window: state, pageFace: { _, _, _ in nil })
        show(sections, shownAt: shownAt, layout: SidebarRows.visibleLayout(services, window: state), launching: launching, failed: failed)
    }

    /// Shows `live` with loading sections filled from the seed, and the
    /// band's `layout` in the same turn, then saves it.
    private func show(_ live: [SidebarRowSection], shownAt: UInt64?, layout: SidebarLayoutDocument, launching: Bool, failed: Set<MachineID>,
                      creating: [PendingWorkspaceRows.Row] = []) {
        var sections = seed.connecting.holdingConnectingLabels(seed.merge(live, launching: launching, failed: failed, unloaded: Set(services.machines.daemons.lazy.filter { !$0.store.isLoaded }.map { MachineID($0.machineID) })))
        // After the merge, so a reconnecting machine's saved rows stand in first (cx-gaq9).
        if !model.groupsByComputer { sections = SSHConnectingRows.adding(services.machines, to: sections, window: state?.id, windows: services.windows.connectingRowWindows(making: state?.id)) }
        let hadDocDrag = model.docDrag != nil
        model.docDrag = services.sidebarDoc.drag(room: state?.profileID.rawValue) // the document's drag half, nil keeps the older resolver
        if let id = state?.id { model.docDrag?.listedElsewhere = WorkspaceLayoutRefs(machines: services.machines).listedElsewhere(window: id, registry: services.windows.registry) }
        model.ungroupedFirst = model.docDrag == nil && !usesMixedOrder
        if !launching { model.awaitsDocument = false } // the launch ended without the document
        if model.layout != layout { model.layout = layout; sectionsPass?.ensureValues() } // a new pin has its value in this turn
        // A pass that lists what the rows show already (a daemon reorder the personal or document order hides, a store
        // snapshot laid over again) sets no sections: no arrange and compare of every row in the main thread's frame.
        let elsewhere = model.docDrag.flatMap { drag in drag.document?.shown?.bandGroupsNotListedHere(drag: drag) }
        rows.show(sections, shownAt: shownAt, creating: (creating, NewWorkspacePlacements.home(services.machines)), unlessShown: hadDocDrag == (model.docDrag != nil),
                  elsewhere: elsewhere)
        selectionHold.flush()
        organizationQueue.drain(loaded: usesPersonalOrganization, local: services.machines.local, run: handle, refuse: refuseOrganization)
        groupFlow.openPendingEditor()
        if seed.isReadyForReveal(sections, launching: launching) { markReadyForReveal() }
        recordSnapshot()
    }

    private func showProfiles(_ profiles: [SidebarProfile], active: SidebarProfileKey?, launching: Bool) {
        if launching, profiles.isEmpty, let seededProfiles {
            if model.profiles != seededProfiles.profiles { model.profiles = seededProfiles.profiles }
            if model.activeProfileID != seededProfiles.active { model.activeProfileID = seededProfiles.active }
            return
        }
        seededProfiles = nil
        if model.profiles != profiles { model.profiles = profiles }
        if model.activeProfileID != active { model.activeProfileID = active }
        // `show` records the snapshot right after, with the new space's rows.
    }

    func recordSnapshot() {
        guard let state else { return }
        snapshotRecorder.record(model, window: state.id, services: services)
    }

    private func markReadyForReveal() {
        guard !isReadyForReveal else { return }
        isReadyForReveal = true
        DebugTimings.markLaunch("sidebar_rows_shown")
        services.launchReveal.markReady(.sidebar)
    }

    /// A window's rows (`observe`'s structural pass, `feed`'s, and the snapshot-first seed). No New Tab page set is an
    /// input: each row names its own (`rowNewTabPages`), so a page made in one workspace maps its row only (ask-bdd706af47).
    static func passSections(_ services: AppServices, window: WindowState, feed: SidebarRowFeed? = nil, faces: SidebarFaceBatch? = nil, rows: SidebarMapping.RowSource? = nil,
                             pageFace: PageFace? = nil, remote: RemoteSectionCache.Use? = nil) -> ([SidebarRowSection], Bool, Set<MachineID>) {
        let machines = services.machines, layout = services.sidebarLayout, muted = services.notifications.preferences.mutedWorkspaces
        let hidesHome = layout.document.hidesHome // an input of each workspace's listing rule (`SidebarRowFeed.lists`) too
        let onboardingVisible = window.onboardingVisibleWorkspaceIDs
        feed?.beginPass(inputs: [muted, DesignSettings.shared.attention.showsOnSidebar, hidesHome, onboardingVisible] as [AnyHashable])
        let (rawSections, launching, failed) = liveSections(
            machines, doc: services.sidebarDoc, registry: services.windows.registry, window: window, creations: services.cloud.creations,
            hidesHome: hidesHome, rowNewTabPages: services.agentTabs, muted: muted,
            top: .make(layout, machines: machines, room: window.profileID.rawValue), pageFace: pageFace ?? services.sidebarPageFace,
            tabTitle: tabTitle(services), rows: rows, listing: feed?.listingSource, groupConfig: services.settings?.snapshot.workspaceGroups ?? WorkspaceGroupConfig(),
            workspaceFilter: { workspace in
                if let onboardingVisible, !onboardingVisible.contains(workspace.id) { return false }
                return AgentLaneStore.shared.keepsWorkspace(workspace, turns: AgentTurnStateStore.shared)
            },
            harnessIcons: { [weak services] in services?.harnessIconLookup ?? .none }, faces: faces, remote: remote)
        let sections = onboardingVisible.map { SidebarRowSection.filter(rawSections, members: $0) } ?? rawSections
        return (SidebarScreenActions(macs: services.macScreenPages.hub?.macScreenAvailability ?? [:], aliases: DaemonService.screenDeviceAliases(in: services.machines.daemons), sharing: services.macScreenPages.hub?.sharesMacScreen ?? false).applying(to: sections), launching && services.windows.restoresSession(window.id), failed) // a new window shows its own rows (#38128)
    }

    /// The window's live sidebar, whether the app is still launching (its
    /// saved rows stand in until then), and the Cloud machines whose first
    /// connection gave up (their launch placeholders end). Rows from the
    /// daemon's launch snapshot, or the last live tree while the session owner restores again, are `.stale` until it answers.
    static func liveSections(_ machines: MachineRegistry, doc: SidebarDocument, registry: WindowRegistryStore,
                             window: WindowState, creations: CloudCreations? = nil, hidesHome: Bool = true,
                             newTabPages: Set<String> = [], rowNewTabPages: AgentTabStore? = nil, muted: Set<String> = [],
                             top: SidebarTopProjection = .legacy, pageFace: @escaping PageFace = { _, _, _ in nil },
                             tabTitle: TabTitle? = nil, rows: SidebarMapping.RowSource? = nil, listing: SidebarMapping.ListingSource? = nil,
                             groupConfig: WorkspaceGroupConfig = WorkspaceGroupConfig(),
                             workspaceFilter: @escaping (WorkspaceModel) -> Bool = {
                                 AgentLaneStore.shared.keepsWorkspace($0, turns: AgentTurnStateStore.shared)
                             }, harnessIcons: @escaping () -> HarnessIconLookup = { .none }, faces: SidebarFaceBatch? = nil, remote: RemoteSectionCache.Use? = nil) -> ([SidebarRowSection], Bool, Set<MachineID>) {
        var sections = Self.sections(machines, doc: doc, members: registry.members(of: window.id), profile: window.profileID, hidesHome: hidesHome,
                                     selection: window.selection, newTabPages: newTabPages, rowNewTabPages: rowNewTabPages, muted: muted, top: top,
                                     pageFace: pageFace, tabTitle: tabTitle, rows: rows, listing: listing, workspaceFilter: workspaceFilter, harnessIcons: harnessIcons, faces: faces, remote: remote)
        // cmux.json `workspaceGroups.byCwd`: a configured group's color and icon.
        sections = WorkspaceGroupConfigLook(config: groupConfig, machines: machines).applying(to: sections)
        if let creations { sections = CloudCreationRows.adding(creations.shown(in: window.id), to: sections) }
        if machines.local.store.isProvisional || machines.local.recovery.isRestoring { sections = SidebarRowSection.stale(sections) }
        // Debug Settings: sample rows to compare the row badges and the row names.
        sections += SidebarRowSection.debugPreviews()
        let failed = Set(machines.cloud.filter { $0.daemon.startup.isUnavailable }.map { MachineID($0.daemon.machineID) })
        // Launching until the saved windows are restored, unless the local daemon is unavailable (the connecting view says why).
        return (sections, registry.isLaunching && !machines.local.startup.isUnavailable, failed)
    }

    /// This window's sidebar: every machine section, listing only the
    /// workspaces the window owns (`WindowRegistry`) in the profile it shows
    /// (`WindowProfiles`).
    /// `selection` is the window's tab selection: each row's type glyph shows its selected tab.
    /// `newTabPages` are the New Tab page tabs (`AgentTabs.pageTabs`); `muted` rows draw the muted mark.
    static func sections(_ machines: MachineRegistry, doc: SidebarDocument, members: [String],
                         profile: ProfileID, hidesHome: Bool = true, selection: @autoclosure @escaping () -> TabSelectionMemory = .init(),
                         newTabPages: Set<String> = [], rowNewTabPages: AgentTabStore? = nil, muted: Set<String> = [], top: SidebarTopProjection = .legacy,
                         pageFace: @escaping PageFace = { _, _, _ in nil }, tabTitle: TabTitle? = nil, rows: SidebarMapping.RowSource? = nil,
                         listing: SidebarMapping.ListingSource? = nil, workspaceFilter: @escaping (WorkspaceModel) -> Bool = {
                             AgentLaneStore.shared.keepsWorkspace($0, turns: AgentTurnStateStore.shared)
                         }, harnessIcons: @escaping () -> HarnessIconLookup = { .none }, faces: SidebarFaceBatch? = nil, remote: RemoteSectionCache.Use? = nil) -> [SidebarRowSection] {
        let visible = WindowProfiles.visible(members, profile: profile, machines: machines)
        let filtered = SidebarRowSection.filter(sections(machines, doc: doc, profile: profile, hidesHome: hidesHome, selection: selection(), newTabPages: newTabPages,
                                                         rowNewTabPages: rowNewTabPages, muted: muted, pageFace: pageFace, tabTitle: tabTitle, rows: rows,
                                                         listing: listing, workspaceFilter: workspaceFilter, harnessIcons: harnessIcons, faces: faces, remote: remote),
                                                members: Set(ClosingWorkspaces.shared.survivors(visible)))
        return top.apply(to: filtered, machines: machines)
    }

    /// Whether the workspace list leaves the home workspace out: only while
    /// a Home item shows it, so it is never unreachable from the sidebar.
    /// The page face of a browser workspace's front tab, given the work tab it
    /// yields its name to (`AppServices.sidebarPageFace`).
    typealias PageFace = (WorkspaceModel, TabModel, TabModel?) -> SidebarMapping.PageFace?
    /// A tab's name in the sidebar (a row's title, its hover card), as its strip names it.
    typealias TabTitle = (WorkspaceModel, TabModel) -> String

    /// The tabs that show the New Tab page, named "New Tab" and badged as a page.
    static func newTabPages(_ tabs: AgentTabStore, in store: DaemonStore?) -> Set<String> {
        RestoredNewTabPages.ids(in: store, tabs: tabs)
    }

    /// The strip's title rule (`TabTitleResolver`) for the sidebar's tab names.
    static func tabTitle(_ services: AppServices) -> TabTitle {
        let titles = TabTitleResolver(services: services)
        return { [weak services] workspace, tab in titles.title(tab, incognito: services?.windows.isIncognito(workspace: workspace)) }
    }

    /// One section per machine: the local daemon, then each Cloud machine
    /// (empty while it connects), with the workspaces and groups of
    /// `profile` (all of them on a machine without that profile).
    /// `selection` is read by each row's mapping (lazily), so a tab switch re-maps rows, not the sidebar.
    static func sections(_ machines: MachineRegistry, doc: SidebarDocument, profile: ProfileID, hidesHome: Bool = true,
                         selection: @autoclosure @escaping () -> TabSelectionMemory = .init(), newTabPages: Set<String> = [],
                         rowNewTabPages: AgentTabStore? = nil, muted: Set<String> = [],
                         pageFace: @escaping PageFace = { _, _, _ in nil }, tabTitle: TabTitle? = nil, rows: SidebarMapping.RowSource? = nil,
                         listing: SidebarMapping.ListingSource? = nil, workspaceFilter: @escaping (WorkspaceModel) -> Bool = {
                             AgentLaneStore.shared.keepsWorkspace($0, turns: AgentTurnStateStore.shared)
                         }, harnessIcons: @escaping () -> HarnessIconLookup = { .none }, faces: SidebarFaceBatch? = nil, remote: RemoteSectionCache.Use? = nil) -> [SidebarRowSection] {
        let showsUnread = DesignSettings.shared.attention.showsOnSidebar
        let selectedTab = { (pane: PaneModel) in selection().selection(in: pane.id) }
        let localHolds = { (id: String) in machines.local.store.workspace(id: id) != nil }
        let rowPages = { (restored: Bool) in rowNewTabPages.map { tabs in { RestoredNewTabPages.shows($1, of: $0, in: tabs, restored: restored) } as (WorkspaceModel, TabModel) -> Bool } }
        var sections = machines.withMachineIcons(SidebarMapping.shared.sections(PersonalSidebar.sections(of: machines.local, room: profile, machines: machines, doc: doc),
                                               machine: machine(for: machines.local, name: Strings.localMachine, kind: .local),
                                               hidesHomeWorkspace: hidesHome, showsUnread: showsUnread, muted: muted, selectedTab: selectedTab, focusedPane: { selection().focusedPane(in: $0.id) },
                                               newTabPages: newTabPages, isNewTabPage: rowPages(true), newTabTitle: Strings.untitledBrowser, pageFace: pageFace,
                                               tabTitle: tabTitle, notificationText: machines.local.store.notificationText(for:),
                                               iconAsset: IconAssetImages.shared.sidebarIcon(owner: machines.local), rowSource: rows, listing: listing, workspaceFilter: workspaceFilter,
                                               harnessIcons: harnessIcons, faces: faces))
        let key: [AnyHashable] = [profile, ObjectIdentifier(doc), newTabPages, showsUnread, rowNewTabPages.map(ObjectIdentifier.init), faces.map(ObjectIdentifier.init)] // a remote machine's sections' inputs (RemoteSectionCache)
        RemoteSectionCache.start(remote, machines: Set(machines.cloud.map(\.daemon.machineID) + machines.ssh.map(\.daemon.machineID) + machines.servers.map(\.daemon.machineID))) // drops the slots of machines that left
        // Each machine's key holds its daemon and its header's owner: a slot maps again for a new one with the same id.
        let remotes: [(DaemonService, AnyObject, () -> SidebarMachine, Bool, String?)] = machines.cloud.map { cloud in (cloud.daemon, cloud, { CloudCreationRows.machine(cloud, compatibility: machines.compatibility(of: cloud.daemon), limits: machines.cloudLimits,
                                                                                 updates: machines.updates) }, showsUnread, Strings.untitledTerminal) } + machines.ssh.map { ssh in (ssh.daemon, ssh, { sshMachine(ssh, machines: machines) }, true, String?.none) }
        for (daemon, owner, header, unread, terminalTitle) in remotes {
            sections += RemoteSectionCache.sections(remote, machine: daemon.machineID, key: key + [ObjectIdentifier(daemon), ObjectIdentifier(owner)]) { machines.withMachineIcons(SidebarMapping.shared.sections(PersonalSidebar.sections(of: daemon, room: profile, machines: machines, doc: doc),
                                                machine: header(), showsUnread: unread, muted: NotificationWorkspaceKey.workspaceIDs(muted, machine: daemon.machineID, localMachine: machines.local.machineID, localHolds: localHolds), selectedTab: selectedTab, focusedPane: { selection().focusedPane(in: $0.id) },
                                                newTabPages: newTabPages, isNewTabPage: rowPages(false), newTabTitle: Strings.untitledBrowser, pageFace: pageFace,
                                                tabTitle: tabTitle, notificationText: daemon.store.notificationText(for:),
                                                iconAsset: IconAssetImages.shared.sidebarIcon(owner: daemon), groupIconAsset: IconAssetImages.shared.sidebarIcon(owner: machines.local),
                                                rowSource: rows, listing: listing, workspaceFilter: workspaceFilter, terminalTitle: terminalTitle, faces: faces)) }
        }
        for session in machines.servers {
            sections += RemoteSectionCache.sections(remote, machine: session.daemon.machineID, key: key + [ObjectIdentifier(session.daemon), ObjectIdentifier(session)]) { machines.withMachineIcons(SidebarMapping.shared.sections(PersonalSidebar.sections(of: session.daemon, room: profile, machines: machines, doc: doc),
                                                machine: session.sidebarMachine(machines: machines),
                                                muted: NotificationWorkspaceKey.workspaceIDs(muted, machine: session.daemon.machineID, localMachine: machines.local.machineID, localHolds: localHolds), selectedTab: selectedTab, focusedPane: { selection().focusedPane(in: $0.id) }, pageFace: pageFace,
                                                tabTitle: tabTitle, notificationText: session.daemon.store.notificationText(for:),
                                                iconAsset: IconAssetImages.shared.sidebarIcon(owner: session.daemon), groupIconAsset: IconAssetImages.shared.sidebarIcon(owner: machines.local),
                                                rowSource: rows, listing: listing, workspaceFilter: workspaceFilter, faces: faces)) }
        }
        return sections
    }

    static func machine(for daemon: DaemonService, name: String, kind: SidebarMachine.Kind, live: Bool = true,
                        compatibility: DaemonCompatibility? = nil) -> SidebarMachine {
        // Connected, else connecting while live; a remote machine's cmux-tui too old to connect (or limited) says Update
        // Required (Available) instead (`SidebarBridgeRules.machineStatus`).
        let connection = switch daemon.store.connectionState {
        case .connected: "connected"
        case .connecting: "connecting"
        case .disconnected: "disconnected"
        case .failed: "failed"
        }
        let compat = compatibility ?? daemon.compatibility, header = SidebarBridgeRules().machineStatus(
            kind: kind, connection: connection, live: live, compatibility: compat?.level.rawValue, startupUnavailable: daemon.startup.isUnavailable)
        return SidebarMachine(id: MachineID(daemon.machineID), name: name, kind: kind, status: header?.status ?? (live ? .connecting : .offline),
                              detail: header?.compatibilityDetail == true ? compat.map(CloudStrings.compatibility) : nil)
    }

    func contextMenu(for target: SidebarContextTarget) -> NSMenu? {
        switch target {
        // A pinned workspace's tile has its row's menu: name, colors, Unpin (a tile's
        // generic item menu had no colors, 2026-10-21), then the tile's Show/Hide Label.
        case .layoutItem(let id):
            if let workspace = pinnedWorkspaceID(ofItem: id),
               let ref = (model.layout.item(id) ?? model.listedItem(id))?.ref,
               let (_, owner) = WorkspaceLayoutRefs(machines: services.machines).workspace(for: ref) {
                SidebarContextMenus.menu(for: .workspaces([workspace]), model: model, services: services, scope: container.themeScope.fullStrength,
                                         trailing: tileRows(id), workspaceMachineID: owner.machineID)
            } else {
                layoutItemMenu(id)?.themeRows(in: container.themeScope.fullStrength)
            }
        case .layoutSection(let id): layoutSectionMenu(id)?.themeRows(in: container.themeScope.fullStrength)
        case .background: withWidgetItems(SidebarContextMenus.menu(for: target, model: model, services: services, scope: container.themeScope.fullStrength))?.themeRows(in: container.themeScope.fullStrength)
        default: SidebarContextMenus.menu(for: target, model: model, services: services, scope: container.themeScope.fullStrength)
        }
    }

    // MARK: Persistence mirror

    /// Applies saved state without animating.
    func restore(width: Double?, hidden: Bool) {
        container.restore(width: width.map { CGFloat($0) }, presentation: hidden ? .hidden : .shown)
    }
}
