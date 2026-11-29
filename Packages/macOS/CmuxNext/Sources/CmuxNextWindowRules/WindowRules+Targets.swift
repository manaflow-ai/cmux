/// The targets ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); this is the error a handler throws when one does not answer.
extension WindowRules {
    /// A rule the FFI did not answer (a pinned FFI without the op), for a handler that refuses then.
    public nonisolated struct Unanswered: Error, CustomStringConvertible, Sendable {
        public var operation: String
        public var description: String { "window rule \(operation) did not answer" }

        public init(operation: String) { self.operation = operation }
    }
}
