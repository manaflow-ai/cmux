import CmuxNextCompat
import Darwin
import os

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
