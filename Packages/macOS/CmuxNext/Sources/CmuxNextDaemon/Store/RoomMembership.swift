/// Which room each workspace is in (plans/cmux-next/data-model.md 3.2): a
/// room follows whole sessions and pins single workspaces. A workspace is
/// in room R when it is pinned to R, or R follows its session and it is
/// pinned to no room. A workspace in no room shows in `default`, so nothing
/// is ever unreachable. Pure value type; the App builds it from the home
/// session's personal state.
public struct RoomMembership: Equatable, Sendable {
    /// A workspace qualified by the session (`registry_id`) that owns it.
    public struct Workspace: Hashable, Sendable {
        public var session: String
        public var key: String

        public init(session: String, key: String) {
            self.session = session
            self.key = key
        }

        /// `workspace` qualified by `session`, the registry id of the daemon that lists it: no lookup by id.
        @MainActor public init(_ workspace: WorkspaceModel, session: String) {
            self.init(session: session, key: workspace.key?.rawValue ?? workspace.id)
        }
    }

    /// Sessions each room follows.
    public var follows: [ProfileID: Set<String>] = [:]
    /// Each pinned workspace's one room, by session then key: `PersonalStore.pinnedRooms` as is, so a membership costs
    /// nothing to make. A session is listed only with a pin, so `pins.isEmpty` means no workspace is pinned.
    public var pins: [String: [String: ProfileID]] = [:]

    public init(follows: [ProfileID: Set<String>] = [:], pins: [String: [String: ProfileID]] = [:]) {
        self.follows = follows
        self.pins = pins
    }

    /// The room `workspace` is pinned to, if any.
    public func pinned(_ workspace: Workspace) -> ProfileID? { pins[workspace.session]?[workspace.key] }

    /// The rooms that show `workspace`, never empty.
    public func rooms(of workspace: Workspace) -> Set<ProfileID> {
        if let pinned = pinned(workspace) { return [pinned] }
        let followers = Set(follows.filter { $0.value.contains(workspace.session) }.keys)
        return followers.isEmpty ? [.defaultProfile] : followers
    }

    /// `rooms(of:).contains(room)` without building the set (the control snapshot asks it per workspace).
    public func contains(_ workspace: Workspace, in room: ProfileID) -> Bool {
        if let pinned = pinned(workspace) { return pinned == room }
        var followed = false
        for (follower, sessions) in follows where sessions.contains(workspace.session) {
            if follower == room { return true }
            followed = true
        }
        return !followed && room == .defaultProfile
    }

    /// Whether no room in `shown` (the rooms the open windows show) shows `workspace`: its space is
    /// hidden, so it hibernates on the shorter clock (design/spaces.md, "Hibernation and the perf plan").
    public func isHidden(_ workspace: Workspace, shown: Set<ProfileID>) -> Bool {
        !shown.contains { contains(workspace, in: $0) }
    }

    /// Whether Delete Space on `room` closes `workspace`
    /// (SPACE-DELETE-CLOSES-ITS-WORKSPACES): no other room shows it. The
    /// daemon applies the same rule (`room_archive::closing_keys`).
    public func closes(_ workspace: Workspace, deleting room: ProfileID) -> Bool {
        room != .defaultProfile && rooms(of: workspace) == [room]
    }

    /// The spaces a window has (Lawrence 2026-12-03: "each window should have its own space"): `current`, the one it
    /// shows, and each room one of its own `workspaces` is in, in `order`. `counts` is asked only for a workspace in a
    /// room not found yet (a Home is in every space's view, so it lists none); the walk ends once every room is found.
    public func spaces(of workspaces: some Sequence<(id: String, workspace: Workspace)>, current: ProfileID, order: [ProfileID],
                       counts: (String) -> Bool) -> [ProfileID] {
        var found: Set<ProfileID> = [current]
        for (id, workspace) in workspaces where found.count < order.count {
            let rooms = rooms(of: workspace)
            if !rooms.isSubset(of: found), counts(id) { found.formUnion(rooms) }
        }
        return order.filter(found.contains)
    }

    /// Pins `workspace` to `room` (Move Workspace to Room), replacing any
    /// other pin.
    public mutating func pin(_ workspace: Workspace, to room: ProfileID) {
        pins[workspace.session, default: [:]][workspace.key] = room
    }
}
