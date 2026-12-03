/// How an action finds what it acts on (cmux-window-rules `targets`): the one "9 is the last"
/// ordinal pick, the one wrapping step, the one "id, then folded name" lookup, the explicit target,
/// a tab group action's tab list, and the refusal a handler's failure becomes.
extension WindowRules {
    /// A rule the FFI did not answer (a pinned FFI without the op), for a handler that refuses then.
    public nonisolated struct Unanswered: Error, CustomStringConvertible, Sendable {
        public var operation: String
        public var description: String { "window rule \(operation) did not answer" }

        public init(operation: String) { self.operation = operation }
    }

    /// An answer naming one index, nil for none.
    struct Index: Decodable { var index: Int? }
}
