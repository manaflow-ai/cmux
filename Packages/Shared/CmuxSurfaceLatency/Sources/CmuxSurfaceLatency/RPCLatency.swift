import Foundation

/// The requests to the Mac that get an `op` of their own in the `rpc` surface. Everything else is
/// `other`, so the number of ops is bounded whatever a future Mac or a new call site sends: a
/// method name is never copied into a record, only looked up here.
public struct RPCCatalog {
    public init() {}
    public enum Channel: Sendable {
        /// The daemon's JSON lines (`cmux-tui` protocol, `cmux.protocol/2` resource requests).
        case daemon
        /// JSON-RPC on the `acpmux` channel.
        case acpmux
    }

    /// The op of requests not in the table.
    public static let other = "other"

    /// A daemon command (`DaemonClient.request`) to its op.
    static let daemon: [String: String] = [
        "send": "daemon_send",
        "ping": "daemon_ping",
        "identify": "daemon_identify",
        "set-client-info": "daemon_set_client_info",
        "attach-surface": "daemon_attach_surface",
        "resize-surface": "daemon_resize_surface",
        "release-surface-size": "daemon_release_surface_size",
        "read-screen": "daemon_read_screen",
        "subscribe": "daemon_subscribe",
        "list-workspaces": "daemon_list_workspaces",
        "list-personal": "daemon_list_personal",
        "list-tab-groups": "daemon_list_tab_groups",
        "create-workspace": "daemon_create_workspace",
        "new-workspace": "daemon_new_workspace",
        "close-workspace": "daemon_close_workspace",
        "new-tab": "daemon_new_tab",
        "new-screen": "daemon_new_screen",
        "new-browser-tab": "daemon_new_browser_tab",
        "new-conversation-tab": "daemon_new_conversation_tab",
        "close-surface": "daemon_close_surface",
        "close-terminal": "daemon_close_terminal",
        "split": "daemon_split",
        "conversation-list": "daemon_conversation_list",
        "home-inbox": "daemon_home_inbox",
        "notification-reply": "daemon_notification_reply",
        "ack-tab-notifications": "daemon_ack_tab_notifications",
        "set-workspace-metadata": "daemon_set_workspace_metadata",
        "agent-session-start": "daemon_agent_session_start",
        "process-info": "daemon_process_info",
        "resolve-terminal": "daemon_resolve_terminal",
        // `cmux.protocol/2` operations.
        "sidebar.get": "daemon_sidebar_get",
        "sidebar_layout.get": "daemon_sidebar_layout_get",
        "workspace.agent_start.get": "daemon_agent_start_get",
    ]

    /// An acpmux JSON-RPC method to its op. `session/prompt` is not here on purpose: it answers
    /// when an agent's whole turn ends (minutes), which is not a request's latency.
    static let acpmux: [String: String] = [
        "initialize": "acpmux_initialize",
        "_acpmux/sessions": "acpmux_sessions",
        "_acpmux/watch": "acpmux_watch",
        "_acpmux/events": "acpmux_events",
        "_acpmux/info": "acpmux_info",
        "_acpmux/harnesses": "acpmux_harnesses",
        "_acpmux/models": "acpmux_models",
        "_acpmux/attachment": "acpmux_attachment",
        "_acpmux/attach": "acpmux_attach",
        "_acpmux/archive": "acpmux_archive",
        "_acpmux/retry": "acpmux_retry",
        "_acpmux/queue_edit": "acpmux_queue_edit",
        "_acpmux/queue_remove": "acpmux_queue_remove",
        "_acpmux/permission_respond": "acpmux_permission_respond",
        "_acpmux/secret_submit": "acpmux_secret_submit",
        "_acpmux/handoff_prepare": "acpmux_handoff_prepare",
        "_acpmux/handoff_start": "acpmux_handoff_start",
        "_acpmux/handoff_discard": "acpmux_handoff_discard",
        "session/new": "acpmux_session_new",
        "session/cancel": "acpmux_session_cancel",
        "session/set_model": "acpmux_session_set_model",
        "session/set_mode": "acpmux_session_set_mode",
        "session/set_config_option": "acpmux_session_set_config",
    ]

    /// Methods not timed at all: a long-running call whose latency is the work, not the request.
    static let untimed: Set<String> = ["session/prompt"]

    /// Ops that fire per keystroke or per frame: only every Nth call is timed, so the hot path
    /// stays a counter bump.
    static let sampleEvery: [String: UInt8] = ["daemon_send": 8]

    /// Every op the table can return, for tests and for the catalog check.
    public static var allOps: Set<String> {
        Set(daemon.values).union(acpmux.values).union([other])
    }

    /// The op for `method` on `channel`: its own code when it is in the table, `other` when it is
    /// not, nil when the method is not timed (`session/prompt`).
    public static func op(channel: Channel, method: String) -> String? {
        switch channel {
        case .daemon: daemon[method] ?? other
        case .acpmux: untimed.contains(method) ? nil : (acpmux[method] ?? other)
        }
    }
}

/// The requests of one channel that are waiting for a reply, with their start times. A channel
/// (an actor) keeps one: ``begin(_:op:reporter:)`` where it registers a request, then one of
/// ``end(_:outcome:reporter:)``, ``drop(_:)`` or ``endAll(outcome:reporter:)`` where the request
/// is answered, fails, is abandoned or the channel ends. A value type: the owner's isolation
/// protects it.
public struct RPCLedger<Key: Hashable & Sendable>: Sendable {
    private struct Entry: Sendable {
        var op: String
        var token: SurfaceLatencyReporter.Token
    }

    private var entries: [Key: Entry] = [:]
    private var calls: UInt8 = 0

    public init() {}

    /// Requests being timed now.
    public var count: Int { entries.count }

    /// Starts timing `key`, unless `op` is nil (not timed), the reporter is off, or the call is
    /// not one of the sampled ones (``RPCCatalog/sampleEvery``).
    public mutating func begin(_ key: Key, op: String?, reporter: SurfaceLatencyReporter) {
        guard let op else { return }
        if let every = RPCCatalog.sampleEvery[op], every > 1 {
            calls &+= 1
            guard calls % every == 0 else { return }
        }
        let token = reporter.begin()
        guard token.isActive else { return }
        entries[key] = Entry(op: op, token: token)
    }

    /// The reply, error or deadline of `key`: records it.
    public mutating func end(_ key: Key, outcome: LatencyOutcome, reporter: SurfaceLatencyReporter) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        reporter.finish(entry.token, surface: .rpc, op: entry.op, outcome: outcome)
    }

    /// `key` is abandoned (cancelled by its caller): nothing is recorded, a person leaving is not a failure.
    public mutating func drop(_ key: Key) {
        entries.removeValue(forKey: key)
    }

    /// The channel ended: every request still waiting is recorded with `outcome`.
    public mutating func endAll(outcome: LatencyOutcome, reporter: SurfaceLatencyReporter) {
        let all = entries
        entries.removeAll()
        for entry in all.values { reporter.finish(entry.token, surface: .rpc, op: entry.op, outcome: outcome) }
    }
}
