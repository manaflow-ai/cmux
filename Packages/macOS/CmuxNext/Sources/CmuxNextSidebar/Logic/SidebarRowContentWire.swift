import CmuxNextDesign
import Foundation

/// The `sidebar_row_content` op's wire (cmux-layout-reducer `sidebar_row_content`): the row title,
/// row badges, row content and profile bar rules run in Rust; Swift sends facts and draws the answer.
nonisolated enum RowContentFFI {
    /// `request` (its `op` names the rule) answered as `Response`; nil when the call fails.
    static func call<Request: Encodable, Response: Decodable>(_ request: Request, as: Response.Type) -> Response? {
        RustSidebarClient.call("sidebar_row_content", request, as: Response.self)
    }

    /// The common `{"index": n}` answer.
    struct Index: Decodable { var index: Int? }
}

/// `StatusIndicatorState` on the wire, tagged by `state`.
nonisolated struct RowStateWire: Codable, Hashable {
    var state: String
    var progress: Double?
    var kind: String?

    init(_ value: StatusIndicatorState) {
        switch value {
        case .idle: state = "idle"
        case let .busy(progress): (state, self.progress) = ("busy", progress)
        case let .paused(progress): (state, self.progress) = ("paused", progress)
        case let .working(progress): (state, self.progress) = ("working", progress)
        case let .waiting(kind): (state, self.kind) = ("waiting", kind?.rawValue)
        case .error: state = "error"
        case .success: state = "success"
        }
    }

    var value: StatusIndicatorState {
        switch state {
        case "busy": .busy(progress: progress)
        case "paused": .paused(progress: progress)
        case "working": .working(progress: progress)
        case "waiting": .waiting(kind: kind.flatMap(StatusBlockedKind.init(rawValue:)))
        case "error": .error
        case "success": .success
        default: .idle
        }
    }
}

/// A workspace's facts as the row rules read them (`sidebar_row_content::row::Facts`).
nonisolated struct RowFactsWire: Encodable {
    var title: String
    var directory, branch, process, status, ports: String?
    var notification_text, pull_request, stage, last_message, description, last_activity: String?
    var tab_count: Int
    var entries: [String]?
    var log: String?
    var has_log, has_progress_label, agent_working: Bool
    var activity: RowStateWire
    var progress_value, progress_error, has_progress, placeholder: Bool

    /// `lastActivity`: the formatted last activity, sent only when a shown element reads it. `chatStatus`: the Agent
    /// status element reads the agent chat's state when no hook reported a status (``SidebarWorkspace/chatStatus``).
    init(_ ws: SidebarWorkspace, lastActivity: String? = nil, chatStatus: Bool = false) {
        title = ws.title
        (directory, branch, process, ports) = (ws.directory, ws.branch, ws.process, ws.ports)
        status = ws.status ?? (chatStatus ? ws.chatStatus : nil)
        (notification_text, pull_request, stage) = (ws.notificationText, ws.pullRequest, ws.stage)
        (last_message, description, last_activity) = (ws.lastMessage, ws.workspaceDescription, lastActivity)
        tab_count = ws.tabs.count
        entries = ws.reported?.entries.map(\.displayText)
        log = ws.reported?.log?.text
        has_log = ws.reported?.log != nil
        has_progress_label = ws.reported?.progressLabel != nil
        agent_working = ws.agentWorking
        activity = RowStateWire(ws.activity)
        progress_value = ws.progress?.value != nil
        progress_error = ws.progress?.isError ?? false
        has_progress = ws.progress != nil
        placeholder = ws.rowState == .placeholder
    }
}
