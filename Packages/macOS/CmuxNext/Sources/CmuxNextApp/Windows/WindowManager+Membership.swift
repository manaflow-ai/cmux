import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import Observation

// Window membership transitions. Every change goes through `transition`,
// which applies one `WindowRegistry` step and then `sync`s controllers and
// each window's selection to it. Window membership is frontend-local: no
// daemon command here (structural moves are sent by their callers).
extension WindowManager {
    // MARK: Transitions

    /// Applies one registry transition. `select` names, per window, the
    /// workspaces the user just moved in; the first becomes selected there. `gesture`: a person asked for that selection in this turn (never a daemon delta). `order`: the daemons' workspace order when the caller built it in this same turn (reconcile).
    @discardableResult
    func transition(select preferred: [String: [String]] = [:], gesture: Bool = false, order: [String]? = nil,
                    _ body: (inout WindowRegistry) -> WindowRegistry.Changes) -> WindowRegistry.Changes {
        let before = registry.value
        let previous = Dictionary(before.windows.map { ($0.id, $0.workspaceIDs) }, uniquingKeysWith: { first, _ in first })
        let live = order ?? services.machines.daemons.flatMap { daemon in registry.orderBuild { Self.orderedIDs(of: daemon, machines: self.services.machines, doc: self.services.sidebarDoc) } }
        let changes = registry.apply { registry in
            let changes = body(&registry)
            shareSpaces(&registry) // the guests follow the owners in the same registry write (`WindowManager+SharedSpaces`)
            registry.order(like: live)
            return changes
        }
        if registry.value != before || !preferred.isEmpty {
            // Focus follows the workspaces: the window that received them.
            let receivers = Array(preferred.keys) + changes.moved.keys.sorted()
            sync(previous: previous, preferred: preferred, receivers: receivers, gesture: gesture)
        }
        return changes
    }

    /// Makes controllers match the registry, all in this main-actor turn so
    /// no frame shows a window without its workspace: opens missing windows,
    /// repairs each window's selection, closes windows the registry removed
    /// or closed (at once), and when the key window closed, makes the window
    /// that received its workspaces key (else the next one in z-order).
    /// Windows whose membership did not change keep their state untouched.
    func sync(previous: [String: [String]], preferred: [String: [String]] = [:], receivers: [String] = [], gesture: Bool = false) {
        let value = registry.value
        for window in value.openWindows where controller(for: window.id) == nil && !deferredWindows.contains(window.id) {
            makeController(for: window)
        }
        repairSelections(previous: previous, preferred: preferred, gesture: gesture)
        // A window Home that moved into a window with a Home closes (cmux#27880).
        services.windowHomes.closeSurplus(previous: previous)
        let closing = controllers.filter { $0.state.id != launchWindowID && value.window($0.state.id)?.isOpen != true }
        let closedKey = closing.contains { $0.window?.isKeyWindow == true }
        for controller in closing { closeProgrammatically(controller) }
        for id in Array(states.keys) where value.window(id) == nil && id != launchWindowID { states[id] = nil }
        if closedKey { handOffKey(to: receivers) }
        checkInvariants()
        // The last incognito window left (closed, or its last workspace
        // closed): its browser data goes.
        endIncognitoSessionIfUnused()
        recordIncognitoWorkspaces()
        recordSaver.scheduleSave()
    }

    /// Makes each window's selection a workspace it lists in its current profile. When that profile has none left
    /// there (closed, moved to another profile or window), the window shows the most recent other profile it holds
    /// workspaces in. `only` repairs that one window: a close hides rows of its own window and no other window lists
    /// them (`WindowRegistryStore.repairs`), so what a close reads does not grow with the other windows' lists.
    func repairSelections(previous: [String: [String]], preferred: [String: [String]] = [:], gesture: Bool = false, only: String? = nil, pressed: Bool = false) {
        let machines = services.machines
        let home = machines.local.store
        for window in registry.repairs(only: only) {
            let state = state(for: window.id)
            let room = state.profileID
            // Read again after each space the window enters: entering a space sets its guests (`spaceDidChange`).
            func members() -> [String] { registry.value.window(window.id)?.workspaceIDs ?? window.workspaceIDs }
            // Its room was deleted (here or by another client); cached rooms can lag.
            if home.personal.isLoaded, !home.isProvisional, home.profile(state.profileID) == nil {
                state.enterProfile(WindowProfiles.fallback(for: state, members: members(), machines: machines) ?? .defaultProfile)
            }
            var visible = WindowProfiles.shown(members(), profile: state.profileID, machines: machines, keeping: !spacesOn ? state.workspaceID.flatMap { pinSelections[$0]?.window == window.id ? $0 : nil } : nil)
            // A window waiting for the workspace it just created in a new
            // or empty room keeps that room (asked only when the room shows nothing).
            if visible.isEmpty, !claims.pending.values.contains(window.id),
               let fallback = WindowProfiles.fallback(for: state, members: members(), machines: machines) {
                state.enterProfile(fallback)
                visible = WindowProfiles.shown(members(), profile: fallback, machines: machines)
            }
            // A room change shows the workspace last shown in that room. A top page over a workspace that left stays up (a chat Bring Back took).
            var wanted = preferred[window.id] ?? [], gone = state.workspaceID.map { !visible.contains($0) } ?? false
            if state.profileID != room, let remembered = state.profileWorkspaces[state.profileID] { wanted.append(remembered) }
            let prior = WindowProfiles.visible(previous[window.id] ?? members(), profile: state.profileID, machines: machines)
            registry.repairSelection(of: window.id, shown: state.workspaceID, previous: prior, members: visible, preferred: wanted, gesture: gesture, pressed: pressed, claimed: { claims.pending[$0] != nil }, orders:
                (controller(for: window.id)?.sidebar.model).map { [$0.drawnWorkspaceOrder().map(\.rawValue), $0.allWorkspaces.map(\.id.rawValue)] } ?? []) { select($0, in: state, keepsCreation: true, keepsPage: gone && !wanted.contains($0 ?? ""), via: gesture ? "repair" : "reconcile-repair") }
        }
    }

    /// Makes the first open receiver key, else our frontmost window.
    private func handOffKey(to receivers: [String]) {
        guard ordersWindowsIn, !services.environment.noActivate else { return }
        let next = receivers.lazy.compactMap { self.controller(for: $0) }.first
            ?? registry.value.recency.lazy.compactMap { self.controller(for: $0) }.first { $0.window?.isVisible == true }
        if let next { bringToFront(next) }
    }

    /// Counts and logs any broken window invariant after a transition.
    private func checkInvariants() {
        let problems = WindowInvariants.problems(self)
        guard !problems.isEmpty else { return }
        noteInvariantViolations(problems)
    }

    /// Sets the window's shown workspace (its own state); see `WindowState.showWorkspace(_:keepsCreation:keepsPage:)`.
    func select(_ workspaceID: String?, in state: WindowState, keepsCreation: Bool = false, keepsPage: Bool = false, via: String = "select") {
        if let workspaceID { enterProfile(of: workspaceID, in: state) }
        if let workspaceID, let machine = services.machines.daemon(forWorkspace: workspaceID)?.machineID { state.machineID = machine }
        state.shownVia = via; state.showWorkspace(workspaceID, keepsCreation: keepsCreation || services.cloud.creations.opens(workspaceID, shownIn: state), keepsPage: keepsPage)
        recordSaver.stateDidChange(state)
    }

    // MARK: Entry points

    /// Shows `workspaceID`: in the window that lists it (brought forward),
    /// else in `state`'s window, which takes it. With `origin` `.thisWindow`
    /// (a person's pick in `state`'s own sidebar) it always shows in `state`'s
    /// window, which takes it from the window that listed it: a click in one
    /// window never acts in another (Lawrence 2026-10-23).
    /// An action run without view-change permission shows nothing. The window
    /// swaps its content in this turn, not on its observation hop (I6).
    func show(workspaceID: String, in state: WindowState, from origin: ShowOrigin = .anywhere) {
        let value = registry.value
        let fronted = services.agentTabs.frontedChats.mac(showingWorkspace: workspaceID)
        let owner = value.owner(of: workspaceID).flatMap { $0 == state.id ? nil : $0 }
        let ownerTarget = owner.flatMap { liveController(for: $0) }
        // window_membership_show: a Mac tab's in-place chat, its open window, a refused sidebar pick (cmux#37371), or a claim here.
        let route = WindowMembershipRules.show(
            viewChangeAllowed: ActionRunScope.viewChangeAllowed(), fronted: fronted != nil, thisWindow: origin == .thisWindow,
            guestHere: value.isGuest(workspaceID, in: state.id), otherOwner: owner != nil,
            ownerOpen: owner.map { value.window($0)?.isOpen == true } ?? false, ownerLive: ownerTarget != nil,
            heldCloud: isHeldCloudWorkspace(workspaceID), windowIncognito: value.isIncognito(state.id),
            ephemeral: EphemeralWorkspaces.isEphemeral(workspaceID, self), normalOpen: value.mostRecentOpen(incognito: false) != nil)
        switch route {
        case .none: return
        case .fronted: if let fronted { return CloudFrontedChats.show(fronted, in: state, from: origin, windows: self) }; return
        case .refuse: return services.registry.refuse(RefusalStrings.incognitoMismatch)
        case .owner, .claim: break
        }
        if DebugWorkspaceSwitch.timer.isRecording, let timed = controller(for: value.owner(of: workspaceID) ?? state.id) ?? controller(for: state.id) {
            DebugWorkspaceSwitch.began(timed)
        }
        if route == .owner, let target = ownerTarget {
            select(workspaceID, in: target.state, via: "show")
            target.showWorkspace(requested: target.state.workspaceID)
            bringToFront(target)
            return
        }
        let openBefore = Set(value.openWindows.map(\.id))
        claim(workspaceID: workspaceID, in: state)
        // An unowned ephemeral workspace went to its own incognito window: that window shows it.
        let after = registry.value
        let newOwner = after.owner(of: workspaceID).flatMap { $0 == state.id ? nil : $0 }
        let target = newOwner.flatMap { liveController(for: $0) }
        let plan = WindowMembershipRules.showAfterClaim(thisWindow: origin == .thisWindow, guestHere: after.isGuest(workspaceID, in: state.id),
                                                        otherOwnerLive: target != nil, ownerWasOpen: newOwner.map(openBefore.contains) ?? false)
        if plan.inOwner, let target {
            target.showWorkspace(requested: target.state.workspaceID)
            if plan.raises { bringToFront(target) }
            return
        }
        liveController(for: state.id)?.showWorkspace(requested: state.workspaceID)
    }

    /// Shows `workspaceID` in window `windowID` (taking it there), as a pick in that window's own
    /// sidebar does; nothing for a window this app does not have.
    func show(workspaceID: String, inWindow windowID: String) {
        guard let state = states[windowID] else { return }
        show(workspaceID: workspaceID, in: state, from: .thisWindow)
    }

    /// Each registered window's workspaces, by window id.
    var membersByWindow: [String: [String]] {
        Dictionary(registry.value.windows.map { ($0.id, $0.workspaceIDs) }, uniquingKeysWith: { first, _ in first })
    }

    /// The open window that lists `workspaceID`, if any.
    func openOwner(of workspaceID: String) -> String? {
        guard let owner = registry.value.owner(of: workspaceID), registry.value.window(owner)?.isOpen == true else { return nil }
        return owner
    }

    /// Shows `workspaceID` where it lives: its window when open, else the
    /// active window takes it, else a new window. Returns that window.
    @discardableResult
    /// An action run without view-change permission files the workspace
    /// into a window (the active one, else a new one behind) without
    /// showing it.
    func reveal(workspaceID: String) -> WindowController? {
        let value = registry.value
        let target = actingWindow(for: workspaceID).flatMap { value.window($0)?.isOpen == true ? controller(for: $0) : nil }
        let plan = WindowMembershipRules.reveal(viewChangeAllowed: ActionRunScope.viewChangeAllowed(), ownerOpen: target != nil, hasActive: active != nil)
        switch plan.route {
        case .owner:
            guard let target else { return nil }
            if plan.shows { select(workspaceID, in: target.state, via: "reveal") }
            return target
        case .claimActive:
            guard let active else { return nil }
            claim(workspaceID: workspaceID, in: active.state, select: plan.shows)
            // An unowned ephemeral workspace went to its own incognito window, not the active one.
            return registry.value.owner(of: workspaceID).flatMap { controller(for: $0) } ?? active
        case .newWindow:
            return openWindow(workspaces: [workspaceID])
        }
    }

    /// Moves `workspaceID` into `state`'s window and selects it there. Use
    /// for workspaces a window just created (drag to the sidebar, New
    /// Workspace), even before the daemon reports them.
    /// A workspace of an incognito window never moves into a normal one,
    /// nor the reverse: refused with a message.
    /// `select` false files it into the window without showing it
    /// (Option on a drop, or a move this client's user did not start).
    func claim(workspaceID: String, in state: WindowState, select requested: Bool = true) {
        let value = registry.value
        let viewChangeAllowed = ActionRunScope.viewChangeAllowed()
        // Asked of only a shown claim with spaces off (#48355), as the rule reads it.
        let room = requested && viewChangeAllowed && !spacesOn
            ? WindowProfiles.room(of: workspaceID, current: state.profileID, machines: services.machines) : nil
        let target = room == nil ? nil : openOwner(of: workspaceID).flatMap { controller(for: $0) }
        // window_membership_claim: an incognito crossing is refused; a held Cloud workspace enters only a window of
        // its kind; one listed here is selected, never taken; another room's shows in its open window, else in a
        // window of its own on that room; else the window takes it. Unshown and not reported yet, it lands quietly.
        let plan = WindowMembershipRules.claim(
            requested: requested, viewChangeAllowed: viewChangeAllowed, crossesIncognito: value.crossesIncognito([workspaceID], to: state.id),
            heldCloud: isHeldCloudWorkspace(workspaceID), ephemeral: EphemeralWorkspaces.isEphemeral(workspaceID, self),
            windowIncognito: value.isIncognito(state.id), pending: claims.pending[workspaceID] != nil,
            unknown: services.machines.workspace(id: workspaceID) == nil, listed: value.lists(workspaceID, in: state.id),
            spacesOn: spacesOn, otherRoom: room != nil, openOwner: target != nil)
        let shows = plan.shows
        switch plan.route {
        case .refuse: return services.registry.refuse(RefusalStrings.incognitoMismatch)
        case .fileHeld: return fileHeldWorkspace(workspaceID, select: shows)
        default: break
        }
        protectIfUnknown([workspaceID], window: state.id)
        if plan.quiet { claims.quiet.insert(workspaceID) }
        switch plan.route {
        case .listed:
            if shows { select(workspaceID, in: state, via: "claim") }
            return
        case .ownerSelects:
            if let target { select(workspaceID, in: target.state, via: "claim") }
            return
        case .openInRoom:
            let windowID = UUID().uuidString.lowercased()
            if let room { self.state(for: windowID).enterProfile(room) }
            openWindow(id: windowID, workspaces: [workspaceID])
            return
        case .move, .refuse, .fileHeld: break
        }
        // The window enters the workspace's room first, so the selection repair after the move finds it shown.
        if shows { enterProfile(of: workspaceID, in: state) }
        transition(select: shows ? [state.id: [workspaceID]] : [:], gesture: true) { $0.move([workspaceID], to: state.id) }
        fileOpenedMachine(of: workspaceID, into: state.id)
    }

    /// Whether `workspaceID` is an ephemeral workspace no window lists.
    func holdsUnownedEphemeral(_ workspaceID: String) -> Bool {
        registry.value.owner(of: workspaceID) == nil && EphemeralWorkspaces.isEphemeral(workspaceID, self)
    }

    /// Whether `workspaceID` is a Cloud machine's workspace no window lists: reconcile holds the
    /// workspaces of a machine nobody opened here (`unopenedCloudWorkspaces`).
    func isHeldCloudWorkspace(_ workspaceID: String) -> Bool {
        guard registry.value.owner(of: workspaceID) == nil, let (_, daemon) = services.machines.workspace(id: workspaceID) else { return false }
        return services.machines.session(daemon.machineID) != nil
    }

    /// Files a held Cloud workspace into a window of its kind: an ephemeral one opens an incognito
    /// window; a normal one joins the most recent open normal window, else opens one.
    func fileHeldWorkspace(_ workspaceID: String, select: Bool) {
        // Placed meanwhile (opening its machine's other workspace re-ran reconcile): it stays there.
        // Nor one a Mac tab shows in place (CloudFrontedChats).
        let normal = registry.value.mostRecentOpen(incognito: false).flatMap { states[$0] }
        let placed = registry.value.owner(of: workspaceID) != nil || services.agentTabs.frontedChats.workspaceIDs.contains(workspaceID)
        switch WindowMembershipRules.fileHeld(placed: placed, ephemeral: EphemeralWorkspaces.isEphemeral(workspaceID, self), normalWindow: normal != nil) {
        case .none: return
        case .incognitoWindow: openWindow(workspaces: [workspaceID], incognito: true, behind: !select)
        case .claimNormal: if let normal { claim(workspaceID: workspaceID, in: normal, select: select) }
        case .newWindow: openWindow(workspaces: [workspaceID], behind: !select)
        }
    }

    /// Opening a Cloud machine (a claim of one of its workspaces) brings its other workspaces in:
    /// reconcile held them while nobody had opened the machine, and nothing else re-runs it after a
    /// claim. They are filed quietly into `windowID`; an ephemeral one goes to an incognito window
    /// through the usual ephemeral placement. An incognito `windowID` takes none of them: closing it
    /// would discard them, so reconcile gives them to a normal window.
    func fileOpenedMachine(of workspaceID: String, into windowID: String) {
        guard !fillingOpenedMachine, opensMachine(workspaceID), let daemon = services.machines.daemon(forWorkspace: workspaceID),
              services.machines.session(daemon.machineID) != nil else { return }
        fillingOpenedMachine = true
        defer { fillingOpenedMachine = false }
        let value = registry.value
        // Only the ids that resolve to this machine, as reconcile counts them: a key a clone shares
        // with another unopened machine resolves there, and filing it would open that machine.
        for workspace in daemon.store.workspaces where !value.isIncognito(windowID) && workspace.id != workspaceID && value.owner(of: workspace.id) == nil
            && claims.pending[workspace.id] == nil && !EphemeralWorkspaces.isEphemeral(workspace.id, self)
            && services.machines.workspace(id: workspace.id)?.1 === daemon {
            claims.pending[workspace.id] = windowID
            claims.quiet.insert(workspace.id)
        }
        reconcileMembership()
    }

    /// Moves workspaces into an existing window and selects the first there;
    /// a window left without workspaces closes. They keep their space, as
    /// Merge All Windows keeps it: a window on another space switches to the
    /// first one's space to show them, as a claim does (cmux#37366).
    /// Returns false when nothing moved (a move between an incognito
    /// window and a normal one is refused with a message).
    @discardableResult
    func moveWorkspaces(_ ids: [String], toWindow windowID: String, select: Bool = true, keepingSpace: Bool = false) -> Bool {
        let state = states[windowID]
        let room = state.flatMap { state in ids.lazy.compactMap({ WindowProfiles.room(of: $0, current: state.profileID, machines: self.services.machines) }).first }
        let windowOpen = registry.value.window(windowID)?.isOpen == true
        let plan = WindowMembershipRules.move(
            select: select, viewChangeAllowed: ActionRunScope.viewChangeAllowed(), windowOpen: windowOpen, empty: ids.isEmpty,
            crossesIncognito: windowOpen && !ids.isEmpty && registry.value.crossesIncognito(ids, to: windowID), spacesOn: spacesOn,
            incognitoSpace: incognitoSpaces[windowID] != nil, hasState: state != nil, keepingSpace: keepingSpace, firstRoom: room)
        let select = plan.select
        switch plan.route {
        case .none: return false
        case .refuse: services.registry.refuse(RefusalStrings.incognitoMismatch); return false
        case .move: break
        }
        // Before the move, so the selection repair after it finds them shown there. A window on another space
        // (New Window opens a new one) used to list them unseen while the window they left closed: in no sidebar.
        // The first that another space shows decides (one still unreported, or already shown here, switches nothing).
        // A window on its own incognito space never leaves it (`switchProfile`).
        // Spaces off (#48355): the window keeps its view, and workspaces of another space join it (a pin, as Move to Space).
        switch plan.space {
        case .pin: if let state { pin(ids, to: state.profileID, selectIn: select ? windowID : nil) }
        case .enterRoom: if let state, let room { state.enterProfile(room) }
        case .keep: break
        }
        transition(select: select ? [windowID: ids] : [:], gesture: true) { $0.move(ids, to: windowID) }
        return true
    }

    /// Opens a new window listing `workspaces` (taken from their windows,
    /// which close when left empty) and showing the first. Returns its
    /// controller; nil when `workspaces` is empty (no window without one).
    /// A workspace the daemon has not reported yet keeps the window off
    /// screen until its content is installed (`contentDidAppear`).
    /// `incognito` marks the new window (a tear-off from an incognito
    /// window whose workspace the daemon has not reported yet); known
    /// workspaces of incognito windows make it incognito anyway, and a mix
    /// of both kinds opens nothing (refused with a message).
    @discardableResult
    func openWindow(id: String = UUID().uuidString.lowercased(), workspaces: [String], frame: CGRect? = nil,
                    incognito: Bool = false, behind: Bool = false) -> WindowController? {
        // window_membership_open: a window an action run without view-change permission opens appears behind;
        // ephemeral workspaces no window lists open an incognito window; held Cloud workspaces of the other kind go
        // to a window of their own kind after; a mix of incognito and normal windows' workspaces opens nothing.
        let value = registry.value
        let plan = WindowMembershipRules.open(workspaces.map { id in
            WindowMembershipRules.OpenWorkspace(id: id, unownedEphemeral: holdsUnownedEphemeral(id), heldCloud: isHeldCloudWorkspace(id),
                                                ephemeral: EphemeralWorkspaces.isEphemeral(id, self), ownerIncognito: value.owner(of: id).map(value.isIncognito))
        }, incognito: incognito, behind: behind, viewChangeAllowed: ActionRunScope.viewChangeAllowed())
        let (behind, incognito, misfits, workspaces) = (plan.behind, plan.incognito, plan.misfits, plan.workspaces)
        guard !workspaces.isEmpty else {
            for id in misfits { fileHeldWorkspace(id, select: !behind) }
            return misfits.first.flatMap { registry.value.owner(of: $0) }.flatMap { controller(for: $0) }
        }
        defer { for id in misfits { fileHeldWorkspace(id, select: false) } }
        if plan.refuse {
            services.registry.refuse(RefusalStrings.incognitoMismatch)
            return nil
        }
        if incognito { registry.apply { $0.markIncognito(id); return WindowRegistry.Changes() } }
        if behind { behindWindows.insert(id) }
        protectIfUnknown(workspaces, window: id)
        transition(select: [id: workspaces], gesture: true) { $0.openWindow(id: id, workspaceIDs: workspaces, frame: frame, behind: behind) }
        // Every Cloud machine the batch opens, once each (a drag can carry several).
        var machines = Set<String>()
        for workspace in workspaces {
            guard opensMachine(workspace), let machine = services.machines.daemon(forWorkspace: workspace)?.machineID, machines.insert(machine).inserted else { continue }
            fileOpenedMachine(of: workspace, into: id)
        }
        guard let controller = controller(for: id) else { return nil }
        if let frame { controller.window?.setFrame(frame, display: true) }
        return controller
    }

    /// Move to New Window's one landing, for every kind of content (tabs, tab groups, panes, screens, workspaces,
    /// workspace groups): `ids` in a new window beside the window they left, stepped on from every open window's frame,
    /// on screen yet or not (`MovedWindowPlacement`), which takes the focus when `select`. When they are all of that
    /// window's workspaces, the window itself moves there: none opens, none is left empty.
    func openMovedWindow(_ ids: [String], from origin: MoveOrigin, select: Bool) {
        let source = origin.window.flatMap(controller(for:))
        let frame = source?.window.map { MovedWindowPlacement().frame(beside: $0.frame, on: ($0.screen ?? NSScreen.main)?.visibleFrame ?? .infinite, avoiding: controllers.compactMap { $0.window?.frame }) }
        let whole = source.map { Set(ids) == Set(registry.members(of: $0.state.id)) } == true
        if whole, let source, let frame { source.window?.setFrame(frame, display: true); recordSaver.stateDidChange(source.state) }
        guard let moved = whole ? source : openWindow(workspaces: ids, frame: frame, incognito: origin.incognito, behind: !select) else { return }
        if select { bringToFront(moved) }; if !whole { WindowOwnSpace.give(moved.state.id, in: self) } // its own space, reached from the switcher
    }

    /// The user closed window `id`: it stays registered, closed, with its
    /// workspaces, as one closed group (Cmd-Shift-T, History, a Dock click).
    /// A daemon without window records records no group: a non-last window's
    /// workspaces then move to the most recent other window, as before.
    /// An incognito window closes for good: its workspaces close too.
    func userClosed(_ id: String) {
        if restoring || !restored { restoreClosed.closed(id) } // the restore must not open it again
        let snapshots = services.sidebarSnapshots
        Task { await snapshots.forget(window: id) }
        let keepsGroup = services.daemon.supports(DaemonCapability.windowRecords.rawValue)
        let changes = transition { $0.close(id, keepsGroup: keepsGroup) }
        discard(changes.discarded)
    }

    /// Reopens the last window after the user closed it (Dock click, Show
    /// cmux). Returns false when no closed window is registered.
    @discardableResult
    func reopenClosedWindow() -> Bool {
        var reopened: String?
        transition { registry in
            reopened = registry.reopen()
            if let reopened { restoreClosed.reopened(reopened) } // reopened on purpose: the restore keeps it open
            return WindowRegistry.Changes()
        }
        guard let reopened, let controller = controller(for: reopened) else { return false }
        bringToFront(controller)
        return true
    }

    /// Closed window `id`'s group was deleted (`WindowRegistry.releaseClosed`).
    func releaseClosedWindow(id: String) {
        transition { registry in
            let changes = registry.releaseClosed(id)
            // Released with no heir it opens again, on purpose: the restore keeps it open.
            if registry.window(id)?.isOpen == true { restoreClosed.reopened(id) }
            return changes
        }
        if registry.value.window(id)?.isOpen == true, let controller = controller(for: id) { bringToFront(controller) }
    }

    /// Reopens closed window `id` (Reopen Closed of its `window` group).
    /// False when it is not a closed window of this app.
    @discardableResult
    func reopenClosedWindow(id: String) -> Bool {
        var reopened = false
        transition { registry in
            reopened = registry.reopen(id: id)
            if reopened { restoreClosed.reopened(id) } // reopened on purpose: the restore keeps it open
            return WindowRegistry.Changes()
        }
        guard reopened, let controller = controller(for: id) else { return false }
        bringToFront(controller)
        return true
    }

    /// Closes a window the registry removed, at once and in the same turn
    /// as the transition (like a standard window close). A fade would keep
    /// the window on screen after its workspace left: either empty or
    /// fighting the receiving window for the same terminal surfaces. Never
    /// runs the user-close transition.
    func closeProgrammatically(_ controller: WindowController) {
        let id = controller.state.id
        guard !programmaticCloses.contains(id), let window = controller.window else { return }
        programmaticCloses.insert(id)
        window.close()
    }

    // MARK: Reconcile with the daemons

    /// Re-runs `reconcileMembership` whenever a machine joins, leaves or
    /// loads, the Cloud machine list changes, or a room's rules change. A
    /// loaded machine's workspace set reaches it through the store's
    /// `onWorkspaceListChanged` hook, never through its order: a move or a
    /// group change keeps every window's membership, and this pass visits
    /// every workspace (sidebar churn B).
    func observeMembership() {
        let machines = services.machines
        let cloud = services.cloud
        membershipObservation?.cancel()
        membershipObservation = Task { [weak self] in
            for await _ in ObservationStream({ () -> [String] in
                [String(cloud.hasLoadedMachines), String(cloud.isSignedIn)]
                    + machines.daemons.map { "\($0.machineID):\($0.store.isLoaded)" }
                    + [Self.profileTags(of: machines.local)] + EphemeralWorkspaces.ephemeralIDs(machines.local).sorted()
            }) {
                self?.reconcileMembership()
                self?.recordIncognitoWorkspaces()
            }
        }
    }

    /// The one place daemon truth prunes and fills windows: dead
    /// workspaces leave their windows (a window left with none closes),
    /// new ones join their claimed window (opening it) or the most recent
    /// one. Runs synchronously from each store's `onWorkspaceListChanged`,
    /// so a window closes in the same turn as the delta that emptied it,
    /// before any observer or frame; the observation loop above covers
    /// machine list and Cloud load changes.
    func reconcileMembership() {
        var live: [String] = []
        var cloud: [[String]] = []
        for daemon in services.machines.daemons {
            installWorkspaceListHook(on: daemon)
            let ids = registry.orderBuild { Self.orderedIDs(of: daemon, machines: services.machines, doc: services.sidebarDoc) }
            for id in ids {
                live.append(id)
                seenMachine[id] = daemon.machineID
            }
            // Only the ids that resolve to this machine: a VM made from another's snapshot keeps its
            // workspace keys, and a window holding the other machine's copy does not open this one.
            if services.machines.session(daemon.machineID) != nil {
                cloud.append(ids.filter { services.machines.workspace(id: $0)?.1 === daemon })
            }
        }
        let liveSet = Set(live)
        var placements = claims.pending
        // A tab moved out of an incognito window into a new workspace (drag,
        // action, CLI) keeps its kind: that workspace goes back to the
        // incognito window it came from, never to a normal one.
        let registered = registry.value
        for id in live where registered.owner(of: id) == nil && placements[id] == nil {
            let tabs = services.workspace(id: id)?.screens.flatMap(\.panes).flatMap(\.tabs).map(\.id) ?? []
            if let home = tabs.lazy.compactMap({ self.incognitoTabHomes[$0] }).first(where: { registered.window($0)?.isOpen == true }) {
                placements[id] = home
            }
        }
        // Before the ephemeral placements: one there is not the person opening the machine, and an
        // unopened machine's ephemeral workspace opens no incognito window either.
        claims.background.formIntersection(claims.pending.keys)
        let unopened = Self.unopenedCloudWorkspaces(cloud, opensMachine: opensMachine) { registered.owner(of: $0) != nil || (placements[$0] != nil && !claims.background.contains($0)) }
        // A background create's claim never places a held workspace (#28609): opening its machine does.
        for id in unopened where claims.background.remove(id) != nil { (claims.pending[id], placements[id]) = (nil, nil); claims.quiet.remove(id) }
        placements.merge(EphemeralWorkspaces.placements(self, live: live.filter { !unopened.contains($0) }, placements: placements)) { claimed, _ in claimed }
        // While an ephemeral workspace is being created here, a new
        // unflagged one of this daemon may be it before its flag arrived:
        // it waits for the create's claim instead of joining a normal window; so does one awaiting its first tab (FirstTabHold).
        // So does one claimed for the launch window before the restore (`awaitsRestore`).
        let held: Set<String> = FirstTabHold.held(liveSet).union(unopened).union(services.agentTabs.frontedChats.workspaceIDs).union(pendingEphemeralWindows.isEmpty ? [] : live.filter { id in
            registered.owner(of: id) == nil && placements[id] == nil
                && services.machines.workspace(id: id).map { $0.1 === services.daemon } == true
        }).union(placements.compactMap { id, window in liveSet.contains(id) && awaitsRestore(window) ? id : nil })
        for id in claims.pending.keys where liveSet.contains(id) && !held.contains(id) { claims.pending[id] = nil; claims.background.remove(id) } // background ⊆ pending (above)
        // A claimed workspace is selected in its window, unless it was
        // claimed quietly (`claim(select: false)`).
        let before = registry.value
        var preferred: [String: [String]] = [:]
        for id in live where before.owner(of: id) == nil && !held.contains(id) {
            if let window = placements[id], !claims.quiet.contains(id) { preferred[window, default: []].append(id) }
        }
        for id in claims.quiet where liveSet.contains(id) && !held.contains(id) { claims.quiet.remove(id) }
        let members = before.windows.flatMap(\.workspaceIDs)
        let dead = Set(members.filter(isDead))
        settleRestoreClosed()
        let fallback = launchWindowID ?? closedLaunchWindowID ?? UUID().uuidString.lowercased()
        transition(select: preferred, gesture: false, order: live) { registry in // a delta: never the person's gesture, whatever run is current
            let changes = registry.reconcile(live: live, dead: dead, placements: placements, held: held, behind: behindWindows,
                                             fallbackWindow: fallback)
            restoreClosed.keepClosed(&registry)
            return changes
        }
        // A workspace that changed profile leaves no trace in membership; one moved in while Spaces is off is selected once its pin lands.
        if registry.value == before, preferred.isEmpty {
            let pinned = pinSelections.isEmpty ? [:] : landedPins()
            repairSelections(previous: [:], preferred: pinned, gesture: !pinned.isEmpty)
        }
        if let launch = launchWindowID, restored, registry.value.window(launch) != nil { launchWindowID = nil }
        settleRestoreClosed()
        rememberIncognitoTabs()
        applyPendingPlacements(live: liveSet)
    }

    /// After the restore, the closed launch window is remembered while a workspace it asked for can still come.
    private func settleRestoreClosed() {
        guard !restoring else { return }
        restoreClosed.settle(in: registry.value, applied: services.daemon.store.appliedSequence) { services.workspace(id: $0) != nil }
    }

    /// Leo 2026-10-29, on agents' Cloud machines in his sidebar: "why is there all this weird stuff at
    /// the bottom of the sidebar". The app connects every Cloud machine of the account, and a machine
    /// starts with a workspace from its image, so reconcile gave the workspace of every lane-pool or
    /// test VM to the most recent window. A Cloud machine's workspaces join a window only once the
    /// person opened that machine here: one of its workspaces is in a window (open or closed) or
    /// claimed for one (Open Machine, New Cloud Workspace, a run with focus). Until then reconcile
    /// holds them, in no sidebar. Returns the workspaces of each Cloud machine in `machines` (its
    /// live workspace ids) that has none `opened` and `opensMachine` (not only agent chats: a Cloud chat's own joins alone; cmux#45947).
    static func unopenedCloudWorkspaces(_ machines: [[String]], opensMachine: (String) -> Bool = { _ in true }, opened: (String) -> Bool) -> Set<String> {
        Set(WindowMembershipRules.unopenedCloud(machines.map { $0.map { .init(id: $0, opened: opened($0), opensMachine: opensMachine($0)) } }))
    }

    func opensMachine(_ id: String) -> Bool { services.machines.workspace(id: id)?.0.holdsOnlyAgentChats != true }

    private func installWorkspaceListHook(on daemon: DaemonService) {
        guard daemon.store.onWorkspaceListChanged == nil else { return }
        daemon.store.onWorkspaceListChanged = { [weak self] in self?.reconcileMembership() }
    }

    /// True when `id` is known gone: its machine is loaded and lacks it, or
    /// it was never seen and every machine that could hold it has loaded.
    func isDead(_ id: String) -> Bool {
        // window_membership_dead: its machine connected and loaded without it, or (an SSH machine or server with no
        // session this run) the Cloud settled, or (a Cloud machine with no daemon) it left the account, never because
        // the Cloud is not connected (P-AUSTIN B7b); never seen, once every machine that could hold it has loaded.
        let alive = claims.pending[id] != nil || services.machines.workspace(id: id) != nil
        var member = WindowMembershipRules.Member(id: id, alive: alive, seen: .unseen)
        if !alive, let machine = seenMachine[id] {
            if let daemon = services.machines.daemon(machine: machine) {
                member.seen = .daemon; member.loaded = daemon.store.isLoaded
            } else if !MachineRegistry.isCloudMachineID(machine) {
                member.seen = .forgotten
            } else {
                member.seen = .cloud
                member.machineLeft = cloudList(services.cloud).machineLeft(listed: services.machines.anyDaemon(machine: machine) != nil)
            }
        }
        let settled = alive ? false : cloudSettled
        return !WindowMembershipRules.dead([member], localLoaded: services.machines.local.store.isLoaded, cloudSettled: settled).isEmpty
    }

    /// Where a previous launch last saw each saved workspace (`WindowStateDocument.workspaceMachines`),
    /// for those this launch has not seen: a workspace on a paused or connecting Cloud machine keeps its window.
    func rememberMachines(of document: WindowStateDocument) {
        seenMachine.merge(document.workspaceMachines) { seen, _ in seen }
    }

    /// Every Cloud machine that could still report workspaces has loaded (`CloudMachineListFacts.settled`).
    private var cloudSettled: Bool {
        cloudList(services.cloud).settled {
            services.machines.cloud.allSatisfy { !$0.machine.status.isLive || $0.daemon.store.isLoaded }
        }
    }

    /// Workspaces the daemon has not reported yet stay alive (and land in
    /// `window` if reconcile sees them as orphans) until it does.
    private func protectIfUnknown(_ ids: [String], window: String) {
        for id in ids where services.machines.workspace(id: id) == nil { claims.pending[id] = window }
    }

    /// The daemon's workspace ids in sidebar order, then any it lists
    /// outside the sidebar.
    /// `doc`: the app's own sidebar document.
    static func orderedIDs(of daemon: DaemonService, machines: MachineRegistry, doc: SidebarDocument) -> [String] {
        if let personal = PersonalSidebar.orderedIDs(of: daemon, machines: machines, doc: doc) { return personal }
        return daemon.store.sidebarOrderedIDs
    }

    /// The room rules (each room's followed sessions, each workspace pin)
    /// and the profile list, so a profile move or a new profile re-runs
    /// reconcile. Not the personal revision: a group change or a placement
    /// bumps it and leaves every window's membership as it was.
    private static func profileTags(of daemon: DaemonService) -> String {
        let personal = daemon.store.personal
        let pins = personal.pins.map { "\($0.sessionID)/\($0.workspaceKey.rawValue)=\($0.profile.rawValue)" }
        let follows = personal.follows.map { "\($0.key.rawValue)>\($0.value.sorted().joined(separator: "+"))" }.sorted()
        return "\(personal.isLoaded)|" + pins.joined(separator: ",") + "|" + follows.joined(separator: ",") + "|"
            + daemon.store.profileIDs.map(\.rawValue).joined(separator: ",")
    }
}
