import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextLayout
import Foundation

// A window is a view of a space (Lawrence 2026-11-15: "if i make a new window, it makes it as a new space, so
// technically it's accessible from my original window. then if i switch to that space from original window, and view a
// terminal, that terminal must be shared"; plans/cmux-next/spaces-overhaul-DESIGN.md rule 6). A window on space R lists
// every workspace of R: the ones it owns, and as guests (`WindowRegistry.Window.guests`) the ones another open window
// owns. The guests follow from the owners, each window's space and the spaces' rules alone, so this is their one writer:
// every membership transition and every space a window enters sets them again. Nothing else adds or drops a guest.
extension WindowManager {
    /// Whether window `id` takes part in shared spaces: open, normal (incognito content never shows in another window,
    /// spaces-overhaul rule 2), with a state.
    private func sharesSpaces(_ id: String, in registry: WindowRegistry) -> Bool {
        registry.window(id)?.isOpen == true && !registry.isIncognito(id) && incognitoSpaces[id] == nil && states[id] != nil
    }

    /// The workspaces of space `profile` that window `id` lists as guests while it shows `profile`: those another open
    /// normal window owns, in those windows' order. The default space is a space like every other: two windows on it list
    /// each other's workspaces, also when the person made no space (a space is the same from every window). Empty until
    /// the home session's spaces load. A Home is each window's own; a workspace no session reports yet has no space to be
    /// shared in. `cache` holds one owner window's answer per space for one pass over the windows (`shareSpaces`).
    func sharedWorkspaces(in profile: ProfileID, for id: String, registry: WindowRegistry, cache: inout [String: [String]]) -> [String] {
        let machines = services.machines
        // A window not opened yet (`openView`) asks for what it would list.
        guard WindowProfiles.membership(machines) != nil, registry.window(id) == nil || sharesSpaces(id, in: registry) else { return [] }
        var shared: [String] = []
        let spaceInstance = spaceInstances.instance(of: profile) // a window of another instance never shares (`SpaceInstances`)
        for other in registry.windows where other.id != id && sharesSpaces(other.id, in: registry) && instance(ofWindow: other.id) == spaceInstance {
            let key = other.id + "\u{1F}" + profile.rawValue
            if let known = cache[key] { shared += known; continue }
            let owned = WindowProfiles.visible(other.ownedIDs, profile: profile, machines: machines).filter { workspace in
                WindowProfiles.qualified(workspace, machines: machines) != nil && services.workspace(id: workspace)?.isAnyHome != true
            }
            cache[key] = owned
            shared += owned
        }
        return shared
    }

    func sharedWorkspaces(in profile: ProfileID, for id: String, registry: WindowRegistry) -> [String] {
        var cache: [String: [String]] = [:]
        return sharedWorkspaces(in: profile, for: id, registry: registry, cache: &cache)
    }

    /// Sets every window's guests for the space it shows now (one window: no guests, and nothing is read; a window a Move Space took from: none, `gatherSources`).
    func shareSpaces(_ registry: inout WindowRegistry) {
        let sharing = registry.windows.filter { sharesSpaces($0.id, in: registry) }
        var cache: [String: [String]] = [:] // each owner window's list is filtered once per space, not once per viewer
        for window in registry.windows {
            let guests = sharing.count > 1 && !self.registry.gatherSources.contains(window.id) ? states[window.id].map { sharedWorkspaces(in: $0.profileID, for: window.id, registry: registry, cache: &cache) } ?? [] : []
            guard !guests.isEmpty || !window.guests.isEmpty else { continue }
            registry.setGuests(guests, of: window.id)
        }
    }

    /// Opens new window `id` as one more view of space `profile`, whose workspaces other windows own (Open Space in New
    /// Window): it lists them all and owns none. Nil when the space has no such workspace (the caller makes one).
    @discardableResult
    func openView(id: String, of profile: ProfileID) -> WindowController? {
        let shared = sharedWorkspaces(in: profile, for: id, registry: registry.value)
        guard !shared.isEmpty else { return nil }
        let state = state(for: id)
        if state.profileID != profile { state.enterProfile(profile) }
        transition(select: [id: shared], gesture: true) { registry in
            registry.openView(id: id, guests: shared)
            return WindowRegistry.Changes()
        }
        return controller(for: id)
    }

    /// The window an action on `workspaceID` acts in: the one the person acts in when it lists the workspace (its own or
    /// a guest), else the workspace's owner. Two windows can list one workspace, so "its window" alone names two.
    func actingWindow(for workspaceID: String) -> String? {
        if let acting = active?.state.id, registry.value.lists(workspaceID, in: acting) { return acting }
        return registry.value.owner(of: workspaceID)
    }

    /// Whether some window holds workspace `id` as a Dock (docked or still being created). A Dock's workspace is never
    /// closed by losing its last tab, whether closed or dragged away: it keeps the empty Dock page.
    func holdsDock(_ id: String) -> Bool { controllers.contains { $0.holdsDock(id) } }

    /// The controllers, the one the person acts in first: a pane or tab that two windows show resolves to theirs.
    var controllersActingFirst: [WindowController] {
        guard controllers.count > 1, let acting = active else { return controllers }
        return [acting] + controllers.filter { $0 !== acting }
    }

    /// A window entered a space (`WindowState.onProfileChange`: a space switch, a selection of another space's
    /// workspace, a selection repair): the guests are set again in this turn, so the window lists the space's shared
    /// workspaces before anything reads its list. Only lists change: no window opens or closes (`setGuests`), and the
    /// caller that moved the window to the space selects what it shows there.
    func spaceDidChange() {
        registry.apply { registry in
            shareSpaces(&registry)
            return WindowRegistry.Changes()
        }
    }
}

// Separate windows (`SpaceInstances`, Lucas 2026-12-06: New Window opens "a fresh instance of cmux"). A window is in the
// instance of the space it shows, and it moves only between spaces of that instance: its space bar, the space keys and
// the space lists show no other. Windows of two instances never share a workspace (`sharedWorkspaces`).
extension WindowManager {
    /// The instance window `id` is in: its space's. Nil for the main instance, and for a window not known yet.
    func instance(ofWindow id: String) -> String? {
        states[id].flatMap { spaceInstances.instance(of: $0.profileID) }
    }

    /// Whether windows `a` and `b` are in one instance: Merge All Windows and Move Space to This Window gather only those.
    func sameInstance(_ a: String, _ b: String) -> Bool { instance(ofWindow: a) == instance(ofWindow: b) }

    /// The local daemon's spaces window `id` lists, in strip order (nil: the active window's).
    func listedSpaces(for id: String? = nil) -> [ProfileID] {
        let order = services.machines.local.store.profileIDs
        return spaceInstances.listed(order, for: (id ?? active?.state.id).flatMap(instance(ofWindow:)))
    }

    /// A switch of `state`'s window to `profile`, a space of another instance (the CLI, a script): the space shows in a
    /// window of its own instance, which comes forward; with none open, a new window opens on it. This window keeps its view.
    func showSpaceOfOtherInstance(_ profile: ProfileID) {
        let target = spaceInstances.instance(of: profile)
        let value = registry.value
        let open = value.openWindows.filter { !value.isIncognito($0.id) && incognitoSpaces[$0.id] == nil }.compactMap { states[$0.id] }
            .filter { spaceInstances.instance(of: $0.profileID) == target }
        guard let other = open.first(where: { $0.profileID == profile }) ?? open.first else {
            if ActionRunScope.viewChangeAllowed() { newWindow(space: profile) }
            return
        }
        switchProfile(profile, in: other)
        if ActionRunScope.viewChangeAllowed(), let controller = controller(for: other.id) { bringToFront(controller) }
    }

    /// Whether workspace `id` belongs to a window of another instance than window `viewer` (nil: the active window's):
    /// the palette's workspace and tab lists leave it out. A workspace no window owns stays in every list.
    func isOfOtherInstance(_ id: String, viewer: String? = nil) -> Bool {
        guard !spaceInstances.bySpace.isEmpty, let owner = registry.value.owner(of: id) else { return false }
        return instance(ofWindow: owner) != (viewer ?? active?.state.id).flatMap(instance(ofWindow:))
    }

    /// Before workspaces `ids` move into window `windowID` (`moveWorkspaces`). Switcher hidden (#48355): the window keeps
    /// its view, and workspaces of another space join it (a pin, as Move to Space). Shown: a selecting move enters the
    /// space of the first that another space of its instance shows. A workspace of a space of another instance
    /// (`SpaceInstances`) joins the space the window shows, so the window never enters another instance's space.
    func enterSpace(of ids: [String], in windowID: String, select: Bool, keepingSpace: Bool) {
        guard incognitoSpaces[windowID] == nil, let state = states[windowID] else { return }
        if keepsView(state) { return pin(ids, to: state.profileID, selectIn: select ? windowID : nil) }
        let foreign = ofOtherInstance(ids, movingTo: windowID), machines = services.machines
        if select, !keepingSpace, let room = ids.lazy.filter({ !foreign.contains($0) }).compactMap({ WindowProfiles.room(of: $0, current: state.profileID, machines: machines) }).first {
            state.enterProfile(room)
        }
        if !foreign.isEmpty { pin(foreign, to: state.profileID) }
    }

    /// The workspaces of `ids` whose space is of another instance than window `windowID`'s.
    func ofOtherInstance(_ ids: [String], movingTo windowID: String) -> [String] {
        guard !spaceInstances.bySpace.isEmpty, let state = states[windowID] else { return [] }
        let here = instance(ofWindow: windowID), machines = services.machines
        return ids.filter { id in
            WindowProfiles.room(of: id, current: state.profileID, machines: machines).map { spaceInstances.instance(of: $0) != here } ?? false
        }
    }

    /// Ends each instance no window is on any more (its last window lost its last workspace, a History entry or a
    /// record went): a space of it that holds workspaces joins the main instance, with its name and defaults; an empty
    /// one is deleted (with `move_to` Default, so a workspace made meanwhile moves, never closes). A space keeps its
    /// mark until the delete lands; a failed delete gives the space to the main instance.
    /// Spaces deleted elsewhere lose their mark. With no separate window this reads nothing.
    func endOrphanInstances() {
        // Only once every saved window has its state: during the restore an instance can look windowless.
        guard case .restored = restorePhase, !isTerminating, !spaceInstances.bySpace.isEmpty else { return }
        let local = services.machines.local.store
        guard local.personal.isLoaded else { return }
        spaceInstances.keep(only: Set(local.profileIDs.map(\.rawValue)))
        // Every window state counts, a pending one too (New Window enters its space before the window registers).
        let live = Set(states.values.compactMap { spaceInstances.instance(of: $0.profileID) })
        let all = spaceInstances.ended(live: live)
        // A space not reported yet joins the main instance now: its instance can no longer end once more to free it.
        for space in all where local.profile(space) == nil { spaceInstances.assign(space, to: nil) }
        let ended = all.filter { local.profile($0) != nil }
        guard !ended.isEmpty else { return }
        let machines = services.machines
        // Empty by the home session's pins and follows, which keep a workspace whose machine is away (an SSH Forget's undo, a
        // Cloud machine not connected yet); no membership read: nothing is deleted.
        let membership = WindowProfiles.membership(machines)
        let empty = ended.filter { space in
            membership.map { m in !m.pins.values.contains { $0.values.contains(space) } && m.follows[space]?.isEmpty != false } ?? false
        }
        for space in ended where !empty.contains(space) { spaceInstances.assign(space, to: nil) }
        guard let connection = machines.local.connection else { return empty.forEach { spaceInstances.assign($0, to: nil) } }
        for space in empty {
            Task { [weak self] in
                do { _ = try await connection.deleteProfile(space, moveTo: .defaultProfile) } catch {
                    self?.services.daemon.logger.error("ending a separate window's space failed: \(String(describing: error), privacy: .public)")
                    self?.spaceInstances.assign(space, to: nil)
                }
            }
        }
    }
}
