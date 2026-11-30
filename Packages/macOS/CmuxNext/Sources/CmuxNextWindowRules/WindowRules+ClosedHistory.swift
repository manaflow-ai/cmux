public import CmuxNextDaemon

/// The daemon's closed history as the app reads it and the undo toast's expected closes
/// (cmux-window-rules `closed`).
extension WindowRules {
    /// A closed item's facts as the history rules read them, with its machine.
    public nonisolated struct ClosedFacts: Encodable, Equatable, Sendable {
        struct Tab: Encodable, Equatable, Sendable {
            var kind: String
            var empty: Bool
            var page: Bool
            var url: String?
        }

        var kind: String
        var grouped: Bool
        var tabs: [Tab]
        var machine: String

        public init(_ item: ClosedItem, machine: String) {
            kind = item.kind.rawValue
            grouped = item.group != nil
            tabs = item.tabs.map { Tab(kind: $0.kind, empty: $0.empty, page: $0.page != nil, url: $0.url) }
            self.machine = machine
        }
    }

    /// What one retention pass deletes, or how long until it looks again (cmux-window-rules
    /// `closed_retention::plan`); neither when the FFI does not answer.
    public struct ClosedRetentionPlan: Decodable, Sendable { public var prune: ClosedRetention.Prune?, afterMs: Int64? }

    public func closedRetentionPlan(_ limits: ClosedRetention, _ items: [ClosedItem], nowMs: UInt64) -> ClosedRetentionPlan {
        struct Facts: Encodable { var maxGroups, maxAgeDays, count: Int, full: Bool, oldestMs: UInt64?, nowMs: UInt64 }
        let facts = Facts(maxGroups: limits.maxGroups, maxAgeDays: limits.maxAgeDays, count: items.count,
                          full: items.count >= SessionStateMirror.closedLimit, oldestMs: items.map(\.closedAtMs).min(), nowMs: nowMs)
        return call("window_closed_retention_plan", facts, as: ClosedRetentionPlan.self) ?? ClosedRetentionPlan(prune: nil, afterMs: nil)
    }

    /// A user's close of `tabs` (id, place before the close) from `panes` in one gesture named `token`.
    /// Nil when the FFI does not answer (nothing waits).
    public func expectClose(_ state: UndoState, token: UInt64, tabs: [(id: String, index: Int)], panes: [String],
                            costly: Bool) -> (state: UndoState, announced: Announced)? {
        struct Request: Encodable { var state: UndoState, token: UInt64, tabs: [UndoState.Tab], panes: [String], costly: Bool }
        struct Outcome: Decodable { var outcome: String, dropped: [UInt64]? }
        struct Reply: Decodable { var state: UndoState, announced: Outcome }
        let request = Request(state: state, token: token, tabs: tabs.map { UndoState.Tab(id: $0.id, index: $0.index) }, panes: panes, costly: costly)
        guard let reply = call("window_close_undo_expect", request, as: Reply.self) else { return nil }
        let announced: Announced = switch reply.announced.outcome {
        case "empty": .empty
        case "repeated": .repeated
        default: .waiting(dropped: reply.announced.dropped ?? [])
        }
        return (reply.state, announced)
    }

    /// Files each recorded item under its waiting gesture: whether one took each item, and the
    /// gestures that settled. Nil when the FFI does not answer.
    public func recordClosed(_ state: UndoState, items: [RecordedItem]) -> (state: UndoState, matched: [Bool], settled: [Settled])? {
        struct Request: Encodable { var state: UndoState, items: [RecordedItem] }
        struct Recorded: Decodable { var matched: [Bool], settled: [Settled] }
        struct Reply: Decodable { var state: UndoState, recorded: Recorded }
        guard let reply = call("window_close_undo_record", Request(state: state, items: items), as: Reply.self) else { return nil }
        return (reply.state, reply.recorded.matched, reply.recorded.settled)
    }

    /// The toast for a close of `tabs`: `shown` the tab count of the close toast its window still
    /// shows, `allowed` the rate limit's answer.
    public func undoToast(tabs: Int, shown: Int?, allowed: Bool) -> ToastShow {
        struct Request: Encodable { var tabs: Int, shown: Int?, allowed: Bool }
        struct Reply: Decodable { var show: String, tabs: Int? }
        guard let reply = call("window_close_undo_toast", Request(tabs: tabs, shown: shown, allowed: allowed), as: Reply.self) else {
            return .new(tabs: tabs)
        }
        switch reply.show {
        case "join": return .join(tabs: reply.tabs ?? tabs)
        case "new": return .new(tabs: reply.tabs ?? tabs)
        default: return .drop
        }
    }
}

extension WindowRules.OwnerFacts {
    /// `recordedWindow`: this app's window the item's record names; `recordedOpen`: whether the
    /// registry knows it open (nil: unknown); `workspaceWindow`: the window listing its workspace.
    public init(kind: ClosedItem.Kind, local: Bool, recordedWindow: String?, recordedOpen: Bool?, workspaceWindow: String?) {
        self.kind = kind.rawValue
        self.local = local
        self.recordedWindow = recordedWindow
        self.recordedOpen = recordedOpen
        self.workspaceWindow = workspaceWindow
    }
}

extension WindowRules.UndoState {
    public struct Tab: Codable, Equatable, Sendable {
        var id: String
        var index: Int
    }
    public struct Expected: Codable, Equatable, Sendable {
        var token: UInt64
        var tabs: [Tab]
        var panes: [String]
        var costly: Bool
        var items: [String]
        var recorded: Int
    }
    /// Each waiting gesture's panes, tab count and recorded tabs (`debug.filepages`).
    public var waiting: [(panes: [String], tabs: Int, recorded: Int)] {
        expected.map { ($0.panes, $0.tabs.count, $0.recorded) }
    }
}

extension WindowRules.RecordedItem {
    public init(id: String, kind: ClosedItem.Kind?, pane: String?, tabs: Int) {
        self.id = id
        self.kind = kind?.rawValue ?? "other"
        self.pane = pane
        self.tabs = tabs
    }
}
