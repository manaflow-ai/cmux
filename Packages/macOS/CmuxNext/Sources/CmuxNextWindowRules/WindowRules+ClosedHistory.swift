/// The daemon's closed history as the app reads it and the undo toast's expected closes
/// (cmux-window-rules `closed`).
extension WindowRules {
    /// A closed item's facts as the history rules read them, with its machine.
    public nonisolated struct ClosedFacts: Encodable, Equatable, Sendable {
        public struct Tab: Encodable, Equatable, Sendable {
            public var kind: String
            public var empty: Bool
            public var page: Bool
            public var url: String?

            public init(kind: String, empty: Bool, page: Bool, url: String?) {
                self.kind = kind
                self.empty = empty
                self.page = page
                self.url = url
            }
        }

        public var kind: String
        public var grouped: Bool
        public var tabs: [Tab]
        public var machine: String

        public init(kind: String, grouped: Bool, tabs: [Tab], machine: String) {
            self.kind = kind
            self.grouped = grouped
            self.tabs = tabs
            self.machine = machine
        }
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
    /// registry knows it open (nil: unknown); `workspaceWindow`: the window listing its workspace;
    /// `shownHere`: the window Cmd-Shift-T is pressed in shows its live workspace.
    public nonisolated init(kindRawValue: String, local: Bool, recordedWindow: String?, recordedOpen: Bool?, workspaceWindow: String?,
                            shownHere: Bool = false) {
        self.kind = kindRawValue
        self.local = local
        self.recordedWindow = recordedWindow
        self.recordedOpen = recordedOpen
        self.workspaceWindow = workspaceWindow
        self.shownHere = shownHere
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
    public nonisolated init(id: String, kindRawValue: String?, pane: String?, tabs: Int) {
        self.id = id
        self.kind = kindRawValue ?? "other"
        self.pane = pane
        self.tabs = tabs
    }
}
