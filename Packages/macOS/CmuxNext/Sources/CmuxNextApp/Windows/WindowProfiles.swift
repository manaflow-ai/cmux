import CmuxNextDaemon
import CmuxNextLayout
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
        return RoomMembership.Workspace(workspace, session: session)
    }

    static func shows(_ id: String, profile: ProfileID, machines: MachineRegistry, membership: RoomMembership?) -> Bool {
        guard let membership, let workspace = qualified(id, machines: machines) else { return true }
        return membership.contains(workspace, in: profile)
    }

    static func visible(_ members: [String], profile: ProfileID, machines: MachineRegistry) -> [String] {
        // No rooms, or none pinning or following anything while `default` shows: every member shows, none is read.
        guard let membership = membership(machines), profile != .defaultProfile || !membership.pins.isEmpty || membership.follows.values.contains(where: { !$0.isEmpty }) else { return members }
        return membership.visible(members, in: profile, local: machines.local.store) { machines.remoteDaemons.map(\.store) }
    }

    /// `visible` without the workspaces whose close is under way (`ClosingWorkspaces`), unless none would be left; plus `keeping`, a member just sent here whose pin has not landed (notify-banner-click), once (`registry.rows`).
    static func shown(_ members: [String], profile: ProfileID, machines: MachineRegistry, registry: WindowRegistryStore, keeping: String? = nil) -> [String] { ClosingWorkspaces.shared.survivors(registry.rows(visible(members, profile: profile, machines: machines), of: members, keeping: keeping)) }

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
    static func fallback(for state: WindowState, members: [String], machines: MachineRegistry, skipping: @MainActor (ProfileID) -> Bool = { _ in false }) -> ProfileID? { // `skipping`: a removed host's Space, which shows nothing (D3)
        let order = state.profileRecency + machines.local.store.profileIDs
        return order.first { profile in
            profile != state.profileID && !skipping(profile) && !visible(members, profile: profile, machines: machines).isEmpty
        }
    }

    /// Workspaces of `daemon` in `room`, in daemon order.
    static func workspaces(of daemon: DaemonService, in room: ProfileID, machines: MachineRegistry) -> [WorkspaceModel] {
        // No rooms, or none pinning or following anything while `default` shows: no workspace's session or key is read.
        guard let membership = membership(machines), room != .defaultProfile || !membership.pins.isEmpty || membership.follows.values.contains(where: { !$0.isEmpty }) else { return daemon.store.workspaces }
        return membership.listed(daemon.store, in: room)
    }
}
