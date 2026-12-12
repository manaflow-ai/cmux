/// A split's plan, Auto Layout's direction, the tab bar refusals and the terminal tables
/// (cmux-window-rules `tabs::panes`). Directions are `left`, `right`, `up`, `down`; edges
/// `left`, `right`, `top`, `bottom`.
extension WindowRules {
    /// Auto Layout's direction for a new pane: the longer side, and the side that has room (nil: neither).
    public func autoDirection(width: Double, height: Double, roomRight: Bool, roomDown: Bool) -> (preferred: String, fitting: String?)? {
        struct Request: Encodable { var width: Double, height: Double, roomRight: Bool, roomDown: Bool }
        struct Reply: Decodable { var preferred: String, fitting: String? }
        return call("window_panes_auto_direction", Request(width: width, height: height, roomRight: roomRight, roomDown: roomDown), as: Reply.self)
            .map { ($0.preferred, $0.fitting) }
    }

    /// What a pane's strip shows (`tabs.stripVisibility`; Rust's `tabs::panes::strip`).
    public nonisolated struct Strip: Decodable, Equatable, Sendable {
        /// The pane draws its strip.
        public var shown: Bool
        /// The setting alone, without the pane's own Show/Hide Tab Bar choice.
        public var shownBySetting: Bool
    }

    /// `visibility` is the setting's value (`auto`, `always`, `whenMultiple`, `never`); `choice` the pane's
    /// own Show (true) or Hide (false) Tab Bar, nil to follow the setting. When the FFI does not answer: shown
    /// unless the pane hid it (the behaviour before the setting).
    public func strip(visibility: String, choice: Bool?, shownTabs: Int) -> Strip {
        struct Request: Encodable { var visibility: String, choice: Bool?, shownTabs: Int }
        return call("window_panes_strip", Request(visibility: visibility, choice: choice, shownTabs: shownTabs), as: Strip.self)
            ?? Strip(shown: choice != false, shownBySetting: true)
    }

    /// The terminal actions that run one Ghostty binding action: (action id, binding).
    public func terminalBindings() -> [(action: String, binding: String)] {
        struct Empty: Encodable {}
        struct Reply: Decodable { var bindings: [[String]] }
        return (call("window_panes_terminal_bindings", Empty(), as: Reply.self)?.bindings ?? []).compactMap { pair in
            pair.count == 2 ? (action: pair[0], binding: pair[1]) : nil
        }
    }

    private nonisolated struct TextRequest: Encodable { var text: String }

    /// A Cmd-K clear's refusal without user content: the known reason it contains, else `other`.
    public func clearFailureKind(_ message: String) -> String {
        struct Reply: Decodable { var kind: String }
        return call("window_panes_clear_failure", TextRequest(text: message), as: Reply.self)?.kind ?? "other"
    }

    /// `path` as one single-quoted shell word; nil when the FFI does not answer.
    public func shellQuoted(_ path: String) -> String? {
        struct Reply: Decodable { var text: String }
        return call("window_panes_shell_quote", TextRequest(text: path), as: Reply.self)?.text
    }

    /// Go to Directory's input for a terminal: Ctrl-U, `cd -- PATH`, Return; nil for an empty
    /// path, one with a control character, or when the FFI does not answer.
    public func goToDirectoryInput(_ path: String) -> String? {
        struct Reply: Decodable { var text: String? }
        return call("window_panes_go_to_directory", TextRequest(text: path), as: Reply.self)?.text
    }
}
