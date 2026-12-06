public import Foundation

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
    }

    /// The caller's pane for the session's new tab: `found` (the store's pane
    /// for this place) when `usable`; nil only when the place names no
    /// caller, so the tab may go to the focused pane. A caller this place
    /// names that the app no longer shows (its workspace closed, its terminal
    /// gone), or whose pane cannot hold the tab, is refused: the focused pane
    /// is the person's, often Home beside the Chief, never the agent's
    /// (https://github.com/manaflow-ai/cmux/issues/74419).
    ///
    /// - Parameters:
    ///   - found: The pane the store finds for ``workspace`` and ``terminal``, or nil.
    ///   - usable: Whether a pane may hold the tab (not an incognito pane).
    /// - Returns: The caller's pane, or nil when the place names no caller.
    /// - Throws: ``AutomationTabError/callerUnavailable`` for a named caller with no usable pane.
    public func callerPane<Pane>(_ found: Pane?, usable: (Pane) -> Bool) throws(AutomationTabError) -> Pane? {
        if let found, usable(found) { return found }
        guard workspace == nil, terminal == nil else { throw .callerUnavailable }
        return nil
    }
}

/// Why a browser session's `tabs.open` opened no tab. Agent-facing protocol
/// text (driver error message), not shown to a person: not localized.
public nonisolated enum AutomationTabError: LocalizedError, Sendable {
    /// No daemon browser tabs, or the new tab did not appear.
    case unavailable
    /// No window with a pane to hold the tab (or only an incognito one).
    case noPane
    /// A Chromium session's tab, and Chromium cannot open tabs (why).
    case chromiumUnavailable(String)
    /// The session's caller (its workspace or terminal) is no longer open, so no pane is its own.
    case callerUnavailable

    public var errorDescription: String? {
        switch self {
        case .unavailable: "the app cannot open a browser tab now"
        case .noPane: "the app has no window with a pane for a new tab"
        case .chromiumUnavailable(let reason): "Chromium cannot open a tab: \(reason)"
        case .callerUnavailable:
            "your workspace and terminal are no longer open in the app, so no tab opened (it would land in the person's workspace); open a new session from your own workspace, or name a tab from tabs.list({ all: true }) with tabs.use(id)"
        }
    }
}
