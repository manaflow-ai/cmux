extension CloudMoveCLI {
    /// What `cmux link agent preflight` answered (``askBeforeMove(from:surface:to:vmKind:)``): the machine's refusal, nil
    /// when the move goes on, and the chat's agent as this Mac's acpmux reports it (its family, else its harness), nil
    /// when it could not be read.
    public struct Preflight: Sendable, Equatable {
        public var refusal: String?
        public var agent: String?
        /// The kind of machine the move asked (`owner`: the person's own).
        public var vmKind: String?
        public init(refusal: String? = nil, agent: String? = nil, vmKind: String? = nil) {
            (self.refusal, self.agent, self.vmKind) = (refusal, agent, vmKind)
        }

        /// The harness a move picks its login by: the chat's agent, else `fallback` (the harness acpmux reported to the
        /// tab, else the tab's record). A chat started from the CLI records none on its tab, which read as Claude, so a
        /// Codex chat carried a Claude login the machine refused (2026-12-05).
        public func harness(_ fallback: String?) -> String? {
            [agent, fallback].lazy.compactMap { $0 }.first { !$0.isEmpty }
        }
    }
}
