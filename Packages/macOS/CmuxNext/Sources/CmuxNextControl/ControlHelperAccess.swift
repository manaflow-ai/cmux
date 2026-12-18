public import Darwin

/// How much of cmux a helper app may use over the control socket (plans/cmux-next/helper-access-DESIGN.md;
/// Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md, "Using cmux from a helper"). A helper with no level is refused, as
/// every helper was before levels existed.
public enum ControlHelperAccess: String, Sendable, Comparable, CaseIterable, Codable {
    /// Reads of the layout: workspaces, panes, tabs, titles, agents' status. No terminal or chat text, no changes.
    case see
    /// What the `cmux` command line can do, less what only a person may (``ControlHelperPolicy``).
    case control

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs == .see && rhs == .control }
}

/// A running helper the person let use cmux: who it is, for the log, and its level.
public struct ControlHelperPeer: Sendable, Equatable {
    /// The helper's id in the list of added helpers (`cmux helper list`).
    public var id: String
    public var name: String
    public var access: ControlHelperAccess

    public init(id: String, name: String, access: ControlHelperAccess) {
        self.id = id
        self.name = name
        self.access = access
    }
}

/// What the control socket knows of the helper apps this cmux started (any-content panes): which processes they are,
/// what the person let each use, and where each request is counted.
///
/// SECURITY: the socket admits a helper, and what it starts, only as that helper: `grant` is asked on every request
/// line, so a level the person took away is gone on the next request. Nothing a request says names the helper or its
/// level: both come from the kernel's peer pid and this app's own list. No socket method changes a level upward
/// without the person's click on cmux's card.
public struct ControlHelperAdmission: Sendable {
    /// The pids of the helpers running now. A peer that is one, or descends from one, is a helper's.
    public var running: @Sendable () -> Set<pid_t>
    /// What the person let the helper with this pid use; nil for none (a helper they gave no access, a build in
    /// Preview, code that is not sealed).
    public var grant: @Sendable (pid_t) -> ControlHelperPeer?
    /// One request of a helper's, by its pid: the method, and the refusal's code when it was refused.
    public var record: @Sendable (pid_t, String, String?) -> Void
    /// Registers the socket's handler for a helper whose level changed: its open event streams end.
    public var onChange: @Sendable (@escaping @Sendable (pid_t) -> Void) -> Void

    public init(running: @escaping @Sendable () -> Set<pid_t> = { [] },
                grant: @escaping @Sendable (pid_t) -> ControlHelperPeer? = { _ in nil },
                record: @escaping @Sendable (pid_t, String, String?) -> Void = { _, _, _ in },
                onChange: @escaping @Sendable (@escaping @Sendable (pid_t) -> Void) -> Void = { _ in }) {
        self.running = running
        self.grant = grant
        self.record = record
        self.onChange = onChange
    }

    /// No helpers: a socket with no any-content panes.
    public static let none = ControlHelperAdmission()
}
