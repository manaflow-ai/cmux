import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Observation

// Which profile each window shows (plans/cmux-next/data-model.md 4). The
// profile is the window's own state (`WindowState.profileID`, persisted in
// the personal projection); membership stays `WindowRegistry`'s. A switch
// changes only what the window lists and shows, in one main-actor turn:
// terminals keep running in the daemon and hidden surfaces take the normal
// hidden-tab path, so nothing restarts or flashes.
extension WindowManager {
    /// Shows `profile` in `state`'s window: the workspaces the window holds
    /// in it (the last one shown there is selected), else the profile's
    /// workspaces no open window showing that profile holds, else a new
    /// workspace created in it: a person's a chat (the New Tab page, David Beyer 2026-11-20), automation's a terminal.
    func switchProfile(_ profile: ProfileID, in state: WindowState, keepingHomes: Bool = false, opensNewTabPage: Bool = ActionRunScope.isPersonsAction()) {
        guard profile != state.profileID else { return }
        // An incognito space lives in its incognito window (spaces-overhaul-DESIGN.md rule 2): switching another
        // window to it shows that window instead, and an incognito space's window never shows a normal space.
        if incognitoSpaces[state.id] != nil { return services.registry.refuse(RefusalStrings.incognitoMismatch) }
        if let owner = incognitoSpaces.first(where: { $0.value == profile })?.key {
            if ActionRunScope.viewChangeAllowed(), let controller = controller(for: owner) { bringToFront(controller) }
            return
        }
        // A space of another instance shows in a window of its own instance (`SpaceInstances`): this window keeps its view.
        if spaceInstances.instance(of: profile) != instance(ofWindow: state.id) { return showSpaceOfOtherInstance(profile) }
        if !spacesShown { state.switchesSpaces = true }
        defer { if let shown = controller(for: state.id) { shown.sidebar.sameTurn.showing(space: state.profileID.rawValue) { shown.showWorkspace(requested: state.workspaceID) } } } // content and sidebar rows in this turn, not on observation hops
        let machines = services.machines
        let members = registry.members(of: state.id)
        var visible = WindowProfiles.visible(members, profile: profile, machines: machines)
        if visible.isEmpty {
            let adoptable = adoptableWorkspaces(in: profile, for: state.id).filter { !keepingHomes || !isAnyHome($0) }
            if !adoptable.isEmpty {
                transition { $0.move(adoptable, to: state.id) }
                visible = adoptable
            }
        }
        // Workspaces of the space that another open window owns show here too, as the same workspaces (a shared space):
        // the window never makes a new one beside them. They are listed once the window is in the space (`spaceDidChange`).
        if visible.isEmpty { visible = sharedWorkspaces(in: profile, for: state.id, registry: registry.value) }
        guard !visible.isEmpty else {
            // Nothing to show there yet: a Remote Space whose host is still connecting or offline waits
            // for that host instead of spawning a bogus local workspace on this Mac.
            state.enterProfile(profile)
            recordSaver.stateDidChange(state)
            switch services.remoteSpaces.resolution(for: profile) {
            case .connecting:
                services.remoteSpaces.waitUntilReady(space: profile, windowID: state.id)
                return
            case .local(let targetDaemon), .remote(let targetDaemon):
                let create = startWorkspace(WorkspaceSpawn(newTabPage: opensNewTabPage), on: targetDaemon, into: state.id)
                Task { _ = try? await create() } // a failure releases the claim (`createFailed`)
                return
            }
        }
        let remembered = state.profileWorkspaces[profile].flatMap { visible.contains($0) ? $0 : nil }
        state.enterProfile(profile)
        select(remembered ?? visible.first, in: state)
    }

    /// Whether the sidebar shows the space switcher (`sidebar.showSpaces`, off by default since
    /// https://github.com/manaflow-ai/cmux/issues/48355). Hidden, a space changes only when the person asks for one
    /// (New Space, Switch to Space, Next Space: the palette, keys, CLI); a workspace of another space reached any
    /// other way (a palette or notification pick, a drag, Merge All Windows) joins this window's view as a pin, so
    /// the sidebar never swaps out unasked. No settings layer (a headless host) shows it.
    var spacesShown: Bool { services.settings.map { $0.snapshot.sidebarSections.showSpaces } ?? true }
    /// Whether `state`'s window keeps its view when one of its workspaces of another space is picked (a pin into the
    /// shown space): the switcher is hidden and the person has not changed this window's space with a space action.
    func keepsView(_ state: WindowState) -> Bool { !spacesShown && !state.switchesSpaces }
    /// Pins the workspaces `room` does not show there, as Move to Space does (switcher hidden, #48355). One membership read for
    /// the batch. `window` selects the first once its pin lands (`landedPins`), when the move asked to select it.
    func pin(_ ids: [String], to room: ProfileID, selectIn window: String? = nil) {
        let machines = services.machines
        guard let membership = WindowProfiles.membership(machines) else { return }
        let moving = ids.compactMap { id in WindowProfiles.qualified(id, machines: machines).map { (id, $0) } }.filter { !membership.contains($0.1, in: room) }
        if let window, let first = moving.first, first.0 == ids.first { pinSelections[first.0] = (window, states[window]?.workspaceID) }
        for (_, workspace) in moving {
            machines.local.send("pin-workspace") { try await $0.pinWorkspace(session: workspace.session, key: WorkspaceKey(rawValue: workspace.key), to: room) }
        }
    }
    /// The moved workspaces whose pin now shows them in their window's space, by window; each is taken once.
    func landedPins() -> [String: [String]] {
        var landed: [String: [String]] = [:]
        for (id, (window, since)) in pinSelections {
            guard !spacesShown, let state = states[window], registry.value.owner(of: id) == window, state.workspaceID == since || state.workspaceID == id else {
                pinSelections[id] = nil; continue
            }
            if WindowProfiles.visible([id], profile: state.profileID, machines: services.machines) == [id] { landed[window, default: []].append(id); pinSelections[id] = nil }
        }
        return landed
    }

    /// Next (+1) or previous (-1) profile of the local daemon that the window lists (its instance's), clamped at
    /// the ends. Returns false when there is none that way.
    @discardableResult
    func stepProfile(by delta: Int, in state: WindowState) -> Bool {
        let order = listedSpaces(for: state.id)
        guard let index = order.firstIndex(of: state.profileID) ?? order.indices.first else { return false }
        let target = min(max(index + delta, 0), order.count - 1)
        guard target != index else { return false }
        switchProfile(order[target], in: state)
        return true
    }

    /// Workspaces of `profile` on every session that no open window
    /// currently showing `profile` holds (hidden in other windows, in the
    /// closed window, or not placed yet), in daemon order.
    func adoptableWorkspaces(in profile: ProfileID, for windowID: String) -> [String] {
        let value = registry.value
        let shownElsewhere = Set(value.openWindows.filter { window in
            window.id != windowID && states[window.id]?.profileID == profile
        }.flatMap(\.workspaceIDs))
        let machines = services.machines
        return machines.daemons.flatMap { WindowProfiles.workspaces(of: $0, in: profile, machines: machines) }
            .map(\.id).filter { !shownElsewhere.contains($0) }
    }

    /// Selecting a workspace of another room (palette, CLI, a
    /// notification) shows that room in the window first.
    /// Switcher hidden (#48355): the window keeps its view, and the workspace joins it (a pin, selected once it lands).
    func enterProfile(of workspaceID: String, in state: WindowState) {
        guard !keepsView(state) else { return pin([workspaceID], to: state.profileID, selectIn: state.id) }
        guard let room = WindowProfiles.room(of: workspaceID, current: state.profileID, machines: services.machines) else { return }
        state.enterProfile(room)
    }

    /// Brings a Remote Space online once its remote daemon connects: adopts its remote workspaces into
    /// the window currently showing `space`, or creates its first workspace on `daemon` if none exist yet.
    func showRemoteSpaceReady(space: ProfileID, daemon: DaemonService, preferredWindowID: String?) {
        let windowState = preferredWindowID.flatMap { states[$0] }.flatMap { $0.profileID == space ? $0 : nil }
            ?? states.values.first { $0.profileID == space }
        guard let windowState else { return }
        let remoteIDs = daemon.store.workspaces.map(\.id)
        if !remoteIDs.isEmpty {
            let owned = Set(registry.members(of: windowState.id))
            let toAdopt = remoteIDs.filter { !owned.contains($0) }
            if !toAdopt.isEmpty { transition { $0.move(toAdopt, to: windowState.id) } }
            let visible = WindowProfiles.visible(registry.members(of: windowState.id), profile: space, machines: services.machines)
            if let pick = visible.first(where: { remoteIDs.contains($0) }) ?? remoteIDs.first {
                select(pick, in: windowState)
                return
            }
        }
        let create = startWorkspace(WorkspaceSpawn(profile: space, newTabPage: false), on: daemon, into: windowState.id)
        Task { _ = try? await create() }
    }

    /// Closes an untouched provisional local workspace created while the Create a Space composer was open
    /// after the person bound that space to a remote computer.
    func closeTemporaryLocalWorkspace(_ id: String) {
        guard let (workspace, daemon) = services.machines.workspace(id: id), daemon.isLocal, let key = workspace.key else { return }
        let tabs = workspace.tabs
        guard tabs.count <= 1, tabs.allSatisfy({ services.agentTabs.isNewTabPage($0.id) }) else { return }
        daemon.send("close-workspace") { connection in
            try await WorkspaceClose.close(key, terminals: [], on: connection)
        }
    }
}

extension DaemonStore {
    /// Returns once this store holds room `id`, or the connection changed.
    /// A command's reply comes before the mirror: rooms arrive through
    /// `personal-changed` and a resync. Event-driven: it observes the store.
    func mirrored(profile id: ProfileID) async {
        guard profile(id) == nil else { return }
        let state = connectionState
        for await done in ObservationStream({ self.profile(id) != nil || self.connectionState != state }) where done {
            return
        }
    }
}

// Folding windows together (Leo 2026-10-29: "having windows be switchable in this way"): one registry transition each;
// workspaces change owner and keep running, an emptied window closes. Incognito never moves (spaces-overhaul rule 2).
extension WindowManager {
    /// Move Space to This Window: `profile`'s workspaces in other normal windows move here, and this window shows `profile`
    /// at its last shown workspace, or keeps its selection when already on it (none elsewhere: a plain switch).
    func bringSpace(_ profile: ProfileID, into state: WindowState) throws {
        let value = registry.value
        guard value.window(state.id) != nil else { throw ActionFailure.invalidTarget(RefusalStrings.windowNotReady) }
        let incognito = value.isIncognito(state.id) || incognitoSpaces[state.id] != nil || incognitoSpaces.values.contains(profile)
        if incognito { throw ActionFailure.invalidTarget(RefusalStrings.incognitoMismatch) }
        let machines = services.machines
        let sources = value.windows.filter { $0.id != state.id && !value.isIncognito($0.id) && incognitoSpaces[$0.id] == nil && sameInstance($0.id, state.id) }
        // Only a window's own workspaces (never its guests, another window's) whose space is known move (one no session reports yet shows in every space); any Home stays.
        let moving = sources.flatMap { WindowProfiles.visible($0.ownedIDs, profile: profile, machines: machines) }.filter { WindowProfiles.qualified($0, machines: machines) != nil && !isAnyHome($0) }
        let givers = sources.filter { !Set($0.ownedIDs).isDisjoint(with: moving) }.map(\.id) // left owning nothing they close; open, they stop viewing shared spaces until they enter one (`gatherSources`)
        try refuseClosingCreating(givers)
        // A CLI or MCP run without focus permission leaves this window's view alone (as `RoomHandlers.startNewSpace`).
        let mayShow = ActionRunScope.viewChangeAllowed()
        guard !moving.isEmpty else {
            if mayShow { switchProfile(profile, in: state, keepingHomes: true) } // another window's Home stays there
            return
        }
        try refuseLocalTabs([state.id] + givers)
        // A window already on the space keeps its selection; else the space's last shown workspace.
        var preferred: [String: [String]] = [:]
        if state.profileID != profile, mayShow {
            let candidates = Set(moving + WindowProfiles.visible(value.window(state.id)?.workspaceIDs ?? [], profile: profile, machines: machines))
            preferred[state.id] = lastShown(in: profile, recency: value.recency, here: state).filter(candidates.contains)
            state.enterProfile(profile)
        }
        registry.gather(into: state.id, from: givers) { transition(select: preferred, gesture: true) { $0.gather(moving, to: state.id, from: givers) } }
        recordSaver.stateDidChange(state)
    }

    /// Merge All Windows: every other open normal window's workspaces move here, keeping their space, and those windows
    /// close; this window keeps its view and takes their last shown workspace per space it never showed.
    func mergeWindows(into state: WindowState) throws {
        let value = registry.value
        guard value.window(state.id) != nil else { throw ActionFailure.invalidTarget(RefusalStrings.windowNotReady) }
        if value.isIncognito(state.id) || incognitoSpaces[state.id] != nil { throw ActionFailure.invalidTarget(RefusalStrings.incognitoMismatch) }
        let sources = value.openWindows.filter { $0.id != state.id && !value.isIncognito($0.id) && incognitoSpaces[$0.id] == nil && sameInstance($0.id, state.id) }
        // Only reported workspaces of the sources' own move (a guest is another window's); a Home and one not reported yet stay in their window, which closes.
        let moving = sources.flatMap(\.ownedIDs).filter { services.workspace(id: $0).map { !$0.isAnyHome } == true }
        guard !sources.isEmpty else { return }
        try refuseClosingCreating(sources.map(\.id))
        try refuseLocalTabs((moving.isEmpty ? [] : [state.id]) + sources.map(\.id))
        // Switcher hidden (#48355): this window keeps its view, and the merged workspaces join it (a pin, as Move to Space).
        if keepsView(state) { pin(moving, to: state.profileID) }
        let order = Dictionary(value.recency.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for source in sources.sorted(by: { order[$0.id, default: .max] < order[$1.id, default: .max] }) {
            guard let other = states[source.id] else { continue }
            var shown = other.profileWorkspaces
            if let workspaceID = other.workspaceID { shown[other.profileID] = workspaceID }
            for (space, id) in shown where space != state.profileID && state.profileWorkspaces[space] == nil { state.profileWorkspaces[space] = id }
        }
        transition { registry in
            defer { for source in sources where registry.window(source.id)?.isOpen == true { _ = registry.close(source.id) } }
            return registry.move(moving, to: state.id)
        }
        recordSaver.stateDidChange(state)
    }

    private func isAnyHome(_ id: String) -> Bool { services.workspace(id: id)?.isAnyHome == true }
    /// Refuses a move out of or into a window keeping its own browser tabs: keyed by pane id (repeats across machines).
    private func refuseLocalTabs(_ windows: [String]) throws {
        let keeps = windows.contains { states[$0]?.localBrowserTabs.all.isEmpty == false }
        if keeps { throw ActionFailure.invalidTarget(RefusalStrings.gatherLocalTabs) }
    }

    /// Refuses a move out of a window still creating a workspace (claim, placement, lane, provisional row): it may anchor
    /// there. A claim on a workspace the window already holds only protects one not reported yet (`protectIfUnknown`).
    private func refuseClosingCreating(_ windows: [String]) throws {
        for window in windows { let rows = PendingWorkspaceRows.shared.rows, held = Set(registry.value.window(window)?.workspaceIDs ?? [])
            WorkspaceLanes.shared.prune(window) { self.services.workspace(id: $0) != nil }
            if claims.pending.contains(where: { $0.value == window && !held.contains($0.key) }) || pendingPlacements.values.contains(where: { $0.window == window })
                || WorkspaceLanes.shared.outstandingCreates(in: window) > 0 || rows.contains(where: { $0.window == window }) {
                throw ActionFailure.invalidTarget(RefusalStrings.gatherWhileCreating)
            }
        }
    }

    /// The workspaces `profile` last showed, best first: shown by a window on it (front first), then remembered.
    private func lastShown(in profile: ProfileID, recency: [String], here state: WindowState) -> [String] {
        let others = recency.filter { $0 != state.id }.compactMap { states[$0] }
        let showing = others.filter { $0.profileID == profile && registry.value.window($0.id)?.isOpen == true }.compactMap(\.workspaceID)
        let remembered = ([state] + others).compactMap { $0.profileWorkspaces[profile] }
        return showing + remembered
    }
}

// The switcher's window marks (design/spaces.md "The switcher (PR 3)"): a window's spaces strip reads every other
// window's space through these, and its Go to Window / Move Here run here (`SpaceWindowMarks.install`).
extension WindowManager: SpaceWindowSource {
    func spaceWindowsShowing() -> [SpaceWindowShowing] {
        let value = registry.value
        let order = Dictionary(value.recency.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return value.openWindows.sorted { order[$0.id, default: .max] < order[$1.id, default: .max] }.compactMap { window in
            states[window.id].map {
                SpaceWindowShowing(windowID: window.id, space: SidebarProfileKey($0.profileID.rawValue),
                                   incognito: value.isIncognito(window.id) || incognitoSpaces[window.id] != nil)
            }
        }
    }

    func spaceWindowIsIncognito(_ windowID: String) -> Bool { isIncognito(window: windowID) }

    func spaceWindowBringToFront(_ windowID: String) {
        if let controller = controller(for: windowID) { bringToFront(controller) }
    }

    func spaceWindowBringHere(_ space: SidebarProfileKey, window windowID: String) {
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .profile, id: space.rawValue), origin: .user)
        invocation.arguments["window"] = .target(ActionTargetRef(kind: .window, id: windowID))
        services.registry.perform("space.bringHere", invocation: invocation)
    }

    func spaceWindowNewIncognitoSpace() { services.registry.perform("space.newIncognito", invocation: ActionInvocation()) }
}
// Leo 2026-11-11: "we wanted the different windows to be accessible through spaces". A window for moved content (Move … to New
// Window, agent fork, tear-off) takes a new space as New Window does (spaces-overhaul rule 3); Open Space in New Window shares (rule 4).
enum WindowOwnSpace {
    /// Window `id` (normal, no Home, spaces on the home daemon) shows a space another open window shows.
    static func shares(_ id: String, in windows: WindowManager) -> Bool {
        let value = windows.registry.value, local = windows.services.machines.local, members = value.window(id)?.ownedIDs ?? []
        guard let state = windows.states[id], value.window(id)?.isOpen == true, !value.isIncognito(id), windows.incognitoSpaces[id] == nil,
              local.supports(DaemonCapability.profiles.rawValue), local.store.personal.isLoaded, !members.isEmpty,
              !members.contains(where: { windows.services.workspace(id: $0)?.isAnyHome == true }) else { return false }
        return value.openWindows.contains { $0.id != id && windows.states[$0.id]?.profileID == state.profileID }
    }
    /// When it shares one, window `id` gets a new space (as New Space) with its own workspaces, never its guests, pinned there once reported.
    static func give(_ id: String, in windows: WindowManager) {
        guard shares(id, in: windows), let state = windows.states[id], let connection = windows.services.machines.local.connection else { return }
        let machines = windows.services.machines, store = machines.local.store, logger = windows.services.daemon.logger, connected = store.connectionState, ids = WindowProfiles.visible(windows.registry.value.window(id)?.ownedIDs ?? [], profile: state.profileID, machines: machines)
        windows.registry.holdOwnSpace(id); windows.spaceDidChange() // it lists only what moved, and falls back to its space once pinned (#45984)
        let instance = windows.instance(ofWindow: id), siblings = Set(windows.spaceInstances.listed(store.profileIDs, for: instance).map(\.rawValue)) // its instance's (`SpaceInstances`)
        let space = ProfileID.generate(), name = RoomStrings.defaultName(siblings.count + 1), browser = store.profile(state.profileID)?.browserProfileID, color = GroupColor.automatic(after: store.profiles.filter { siblings.contains($0.id.rawValue) }.compactMap(\.color))
        windows.spaceInstances.assign(space, to: instance)
        Task { do {
                _ = try await connection.createProfile(name: name, id: space, color: color.rawValue, browserProfileID: browser)
                let reported = { ids.compactMap { WindowProfiles.qualified($0, machines: machines) } } // one made for the move may not be yet
                let waiting = Task { await store.mirrored(profile: space); for await done in ObservationStream({ reported().count == ids.count || store.connectionState != connected }) where done { break } }
                let bound = DemandTimer(owner: "WindowOwnSpace.give"); bound.schedule(after: .seconds(10)) { waiting.cancel() }; await waiting.value; bound.cancel() // a reconnect or 10 s
                for workspace in reported() { try await connection.pinWorkspace(session: workspace.session, key: WorkspaceKey(rawValue: workspace.key), to: space) }
            } catch { logger.error("own space for a new window failed: \(String(describing: error), privacy: .public)"); windows.registry.spaceEntered(id); windows.spaceDidChange() } } // a view of its space again
    }
}
