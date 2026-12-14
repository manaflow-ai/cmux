/// Where a browser session's new tab opens: beside the session's caller.
///
/// The browser host fills it on `tabs.open` from what the caller's client
/// stated when the session opened (`callerWorkspace`, from
/// `CMUX_WORKSPACE_ID`; `callerTerminal`, from `CMUX_TUI_TERMINAL_ID`). The
/// app opens the tab in the caller's own workspace, never the focused one;
/// with neither field it falls back to the focused pane.
public nonisolated struct AutomationTabPlace: Sendable, Equatable {
    /// The caller's workspace key, or nil.
    public var workspace: String?
    /// The caller's terminal id (`term_…`), or nil.
    public var terminal: String?
    /// Display metadata from the host. Never used for routing or deciding access.
    public private(set) var groupSession: String?
    public private(set) var groupLabel: String?

    /// A place from its two fields.
    ///
    /// - Parameters:
    ///   - workspace: The caller's workspace key, or nil.
    ///   - terminal: The caller's terminal id, or nil.
    public init(workspace: String? = nil, terminal: String? = nil) {
        self.workspace = workspace
        self.terminal = terminal
    }

    /// The place a `tabs.open` call's params name (`callerWorkspace`,
    /// `callerTerminal`); a field that is not a non-empty string is ignored.
    /// The rule is Rust's (cmux-browser-rules `driver.rs` `TabPlace`, op
    /// `browser_rules_automation_tab_place`).
    ///
    /// - Parameter params: The call's params.
    public init(_ params: DriverJSON) {
        let request = BrowserRulesFFI.foundation(params) as? [String: Any] ?? [:]
        guard case .object(let fields)? = BrowserRulesFFI.call("tab_place", request) else {
            self.init()
            return
        }
        self.init(workspace: fields["workspace"]?.stringValue, terminal: fields["terminal"]?.stringValue)
        if case .object(let input) = params, case .object(let group)? = input["callerGroup"],
           case .string(let session)? = group["session"], !session.isEmpty {
            groupSession = session
            if case .string(let label)? = group["label"] { groupLabel = label }
        }
    }
}
