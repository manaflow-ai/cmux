import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import Foundation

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
