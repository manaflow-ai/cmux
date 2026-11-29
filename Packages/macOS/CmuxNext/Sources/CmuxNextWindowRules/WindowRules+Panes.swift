/// The panes ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); this reads the terminal bindings' pairs.
extension WindowRules {
    /// The terminal actions that run one Ghostty binding action: (action id, binding).
    public func terminalBindings() -> [(action: String, binding: String)] {
        terminalBindingPairs().compactMap { pair in pair.count == 2 ? (action: pair[0], binding: pair[1]) : nil }
    }
}
