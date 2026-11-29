import CmuxNextDaemon
import CmuxNextSidebar

/// Which of a window's workspaces its current room shows
/// (plans/cmux-next/data-model.md 3.2 and 4). Rooms are personal state of
/// the home session (the local daemon); their rules (follow sessions, pin
/// workspaces) apply to the workspaces of every session. Without personal
/// state (a home daemon lacking `profiles-v1`) there is one implicit room
/// that shows everything (read-only fallback). A workspace no session
/// reports yet (just created for a window) shows.
@MainActor
enum WindowProfiles {
    /// The home session's room rules, or nil in the fallback. O(1): the pins come as the store's own index.
    static func membership(_ machines: MachineRegistry) -> RoomMembership? {
        let personal = machines.local.store.personal
        guard personal.isLoaded else { return nil }
        return RoomMembership(follows: personal.follows, pins: personal.pinnedRooms)
    }

    /// `workspaceID` qualified by the session that owns it.
    static func qualified(_ workspaceID: String, machines: MachineRegistry) -> RoomMembership.Workspace? {
        guard let (workspace, daemon) = machines.workspace(id: workspaceID), let session = daemon.store.registryID else { return nil }
        return RoomMembership.Workspace(session: session, key: workspace.key?.rawValue ?? workspace.id)
    }

    static func shows(_ workspaceID: String, profile: ProfileID, machines: MachineRegistry,
                      membership: RoomMembership?) -> Bool {
        guard let membership, let workspace = qualified(workspaceID, machines: machines) else { return true }
        return membership.contains(workspace, in: profile)
    }

    /// `workspace` of `session` (the registry id of the daemon listing it) qualified without looking it up again.
    static func qualified(_ workspace: WorkspaceModel, session: String) -> RoomMembership.Workspace {
        RoomMembership.Workspace(session: session, key: workspace.key?.rawValue ?? workspace.id)
    }

    static func visible(_ members: [String], profile: ProfileID, machines: MachineRegistry) -> [String] {
        // No rooms, or none pinning or following anything while `default` shows: every member shows, none is read.
        guard let membership = membership(machines), profile != .defaultProfile || !membership.pins.isEmpty || membership.follows.values.contains(where: { !$0.isEmpty }) else { return members }
        // One lookup for the pass: each daemon's list is read once, not once per member (field hang 68046daecf).
        let lookup = machines.workspaceLookup()
        return members.filter { id in
            guard let (workspace, daemon) = lookup(id), let session = daemon.store.registryID else { return true }
            return membership.contains(qualified(workspace, session: session), in: profile)
        }
    }

    /// `visible` without the workspaces whose close is under way (`ClosingWorkspaces`), unless none would be left; plus `keeping`, a member just sent here whose pin has not landed (notify-banner-click).
    static func shown(_ members: [String], profile: ProfileID, machines: MachineRegistry, keeping: String? = nil) -> [String] {
        ClosingWorkspaces.shared.survivors((visible(members, profile: profile, machines: machines) + (keeping.flatMap { members.contains($0) ? [$0] : nil } ?? [])).reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
    }

    /// The room a workspace is in for "select it and switch the window":
    /// its pin, else the first following room in room order, else nil when
    /// it shows in every room (fallback) or in `current`.
    static func room(of workspaceID: String, current: ProfileID, machines: MachineRegistry) -> ProfileID? {
        guard let membership = membership(machines), let workspace = qualified(workspaceID, machines: machines) else { return nil }
        let rooms = membership.rooms(of: workspace)
        guard !rooms.contains(current) else { return nil }
        return machines.local.store.profileIDs.first(where: rooms.contains)
    }

    /// The room a window falls back to when its current one has no
    /// workspace left there: the most recent it showed that still has one,
    /// else any room with one (room order). Nil when none has one.
    static func fallback(for state: WindowState, members: [String], machines: MachineRegistry) -> ProfileID? {
        let order = state.profileRecency + machines.local.store.profileIDs
        return order.first { profile in
            profile != state.profileID && !visible(members, profile: profile, machines: machines).isEmpty
        }
    }

    /// Workspaces of `daemon` in `room`, in daemon order.
    static func workspaces(of daemon: DaemonService, in room: ProfileID, machines: MachineRegistry) -> [WorkspaceModel] {
        // No rooms, or none pinning or following anything while `default` shows: no workspace's session or key is read.
        guard let membership = membership(machines), room != .defaultProfile || !membership.pins.isEmpty || membership.follows.values.contains(where: { !$0.isEmpty }) else { return daemon.store.workspaces }
        // The list names its own daemon: qualify each workspace by it, never look it up again by id (field hangs
        // 68046daecf, 8037fb8209: a lookup per workspace was one observation access, and for a remote daemon one
        // local miss and one remote-daemon array, each, on the main thread of every sidebar pass).
        guard let session = daemon.store.registryID else { return daemon.store.workspaces }
        return daemon.store.workspaces.filter { membership.contains(qualified($0, session: session), in: room) }
    }
}
