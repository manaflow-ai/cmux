/// Where a new workspace goes, as the app knows it at the press (`workspace-create-place-v1`): the workspace the
/// window shows then and the person's `workspaces.newPlacement`. A create that carries it is placed once by the
/// daemon, where it rests, so the app sends no move after it. Without it the daemon places a new workspace by its
/// own active workspace, which follows the last create of any client, and the app's move corrected that in a
/// second write: the new row was written into the group of the create before it and then moved.
///
/// The code that starts a create runs its work inside ``carrying(_:for:_:)``. Every request that work sends to make
/// that workspace (`create-workspace`, or `create-terminal` making its workspace) then reads the same place
/// (``carried(for:)``); a request for another workspace, and a create started elsewhere, carry none.
///
/// ```swift
/// let place = WorkspaceCreatePlace(current: shown, placement: .afterCurrent)
/// let created = try await WorkspaceCreatePlace.carrying(place, for: key) {
///     try await connection.createWorkspaceWaitingForReply(name: "shell", key: key)
/// }
/// ```
public struct WorkspaceCreatePlace: Sendable, Equatable, Encodable {
    /// `workspaces.newPlacement` as the daemon names its values.
    public enum Placement: String, Sendable, Encodable {
        case top
        case afterCurrent = "after_current"
        case bottom
    }

    /// The workspace the window shows at the press, by key; nil: none (a top page).
    public var current: String?
    /// The person's setting.
    public var placement: Placement

    /// - Parameters:
    ///   - current: The workspace the window shows at the press, by key; nil: none.
    ///   - placement: The person's setting.
    public init(current: String?, placement: Placement) {
        self.current = current
        self.placement = placement
    }

    /// The place bound for the create of one workspace. A task the create's work starts inherits the binding and
    /// can outlive the create; the key keeps it from reaching a later workspace's create.
    private struct Bound: Sendable {
        var key: WorkspaceKey
        var place: WorkspaceCreatePlace
    }

    @TaskLocal private static var bound: Bound?

    /// Runs `work`, the create of workspace `key`, with `place` carried by the requests that make it. Nil carries
    /// nothing: the daemon places the workspace by its own state.
    public static func carrying<T>(_ place: WorkspaceCreatePlace?, for key: WorkspaceKey,
                                   _ work: () async throws -> T) async rethrows -> T {
        // concurrency-allow: the async overload binds inside the caller's task
        try await $bound.withValue(place.map { Bound(key: key, place: $0) }, operation: work)
    }

    /// The place the running create carries for workspace `key`; nil outside a create of it.
    public static func carried(for key: WorkspaceKey?) -> WorkspaceCreatePlace? {
        guard let bound, bound.key == key else { return nil }
        return bound.place
    }

    enum CodingKeys: String, CodingKey {
        case current, placement
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(current, forKey: .current)
        try c.encode(placement, forKey: .placement)
    }
}

extension CreateTerminalRequest {
    /// This request with the place the running create carries for workspace `key`, when the request makes that
    /// workspace (`createWorkspace`); else as it is: a terminal for a workspace that exists places nothing.
    func carryingPlace(of key: WorkspaceKey) -> CreateTerminalRequest {
        guard createWorkspace == true else { return self }
        var request = self
        request.place = WorkspaceCreatePlace.carried(for: key)
        return request
    }
}
