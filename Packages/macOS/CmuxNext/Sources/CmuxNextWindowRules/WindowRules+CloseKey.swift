/// What Cmd-W or Shift-Cmd-W naming no object does in a main window (cmux-window-rules `close_key`,
/// plans/cmux-next/close-keys.md).
extension WindowRules {
    /// What one main window holds when the key is pressed (`close_key::CloseKeyFacts`).
    public nonisolated struct CloseKeyFacts: Encodable, Equatable, Sendable {
        /// `tab` (Cmd-W, `closeTab`) or `workspace` (Shift-Cmd-W, `closeWorkspace`).
        public var key: String
        public var chiefPanelHasKeys = false
        public var settling = false
        public var topPage = false
        public var shownIsHome = false
        public var shownTabs = 0
        public var tabsThisKeyCloses = 0
        public var otherWorkspaces = 0
        public var otherHomeTabs = 0

        /// The facts of action `id`'s key, nil for an action that is not a close key.
        public init?(action id: String) {
            switch id {
            case "closeTab": key = "tab"
            case "closeWorkspace": key = "workspace"
            default: return nil
            }
        }
    }

    /// What the key does.
    public nonisolated enum CloseKeyDecision: String, Decodable, Equatable, Sendable {
        /// Hide the Chief panel; the stage under it takes the keys.
        case hideChiefPanel
        /// Close the window as its close button does.
        case closeWindow
        /// The action's own handler.
        case run
    }

    /// The decision for `facts`; `run` (the handler, as before the rule) when the FFI does not answer.
    public func closeKey(_ facts: CloseKeyFacts) -> CloseKeyDecision {
        struct Reply: Decodable { var decision: CloseKeyDecision }
        return call("window_close_key", facts, as: Reply.self)?.decision ?? .run
    }
}
