public import Darwin
import os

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

/// Whose a control connection is, asked again on each request line.
enum ControlPeerAdmission: Equatable, Sendable {
    case refused
    /// A helper the person gave no access to cmux, or something it started.
    case helperWithoutAccess
    /// The person, or a program of theirs the access mode admits.
    case admitted
    /// The helper with this pid, or something it started, at the level the person gave it.
    case helper(pid_t, ControlHelperPeer)
}

extension ControlPeerAncestry {
    /// The one of `pids` that `pid` is or descends from, nearest first; nil for none.
    func root(of pid: pid_t, among pids: Set<pid_t>) -> pid_t? {
        guard !pids.isEmpty else { return nil }
        var current = pid
        for _ in 0..<128 {
            if pids.contains(current) { return current }
            guard current > 1, let process = lookup(current), process.parent != current, process.parent > 0 else { return nil }
            current = process.parent
        }
        return nil
    }
}

/// The open `events.stream` connections of helpers, by the helper's pid: they end when its level changes.
final class ControlHelperStreams: Sendable {
    private let streams = Mutex<[ControlConnectionID: pid_t]>([:])

    func insert(_ id: ControlConnectionID, helper: pid_t?) {
        guard let helper else { return }
        streams.withLock { $0[id] = helper }
    }

    func remove(_ id: ControlConnectionID) {
        _ = streams.withLock { $0.removeValue(forKey: id) }
    }

    func connections(of helper: pid_t) -> [ControlConnectionID] {
        streams.withLock { $0.filter { $0.value == helper }.map(\.key) }
    }
}

extension ControlSocketServer {
    /// The level of the helper with pid `helper` changed: its event streams end (it opens one again if it still may),
    /// so a stream never outlives the level that allowed it. Requests need nothing: each is checked as it comes.
    func helperAccessChanged(_ helper: pid_t) {
        let ids = helperStreams.connections(of: helper)
        guard !ids.isEmpty else { return }
        let open = state.withLock { state in ids.compactMap { state.connections[$0] } }
        open.forEach { $0.close() }
        controlHelperLog.notice("closed \(open.count, privacy: .public) event stream(s) of helper pid \(helper, privacy: .public): its access changed")
    }
}

let controlHelperLog = Logger(subsystem: "com.cmuxterm.app.next", category: "control-helper")
