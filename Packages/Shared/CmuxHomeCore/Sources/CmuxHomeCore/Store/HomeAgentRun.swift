public import Foundation

/// Persisted messages exchanged with agents during one Chief run, independent of its live reply.
public struct HomeAgentRun: Hashable, Sendable {
    /// A message step; revisions replace the same step without adding another row.
    public struct Message: Hashable, Sendable {
        public var id: String
        public var sequence: UInt64
        public var revision: UInt64
        public var peer: String
        public var outgoing: Bool
        public var text: String
        public var date: Date
        /// The prompt's `_meta.cmux.sender` (`human:<participant>`, `chief:<id>`); nil when it has none.
        public var sender: String?
        /// True for a message to the agent that waits with it in the Chief's queue (the spawn answer's
        /// `- a<N>: queued` line, or a tell's `outcome: queued`): the agent has not started yet.
        public var queued: Bool
        /// True for a message to the agent that never reached it: its tell failed (`no subagent a12`, a tool error)
        /// or was refused (`outcome: refused.`). The agent's own chat keeps it, marked failed; the Chief chat draws no
        /// row for it, and it never makes the agent's pill read as working (cmux#66633: two failed tells drew pills
        /// whose time ran on forever).
        public var failed: Bool

        public init(id: String, sequence: UInt64, revision: UInt64, peer: String, outgoing: Bool, text: String, date: Date,
                    sender: String? = nil, queued: Bool = false, failed: Bool = false) {
            self.id = id
            self.sequence = sequence
            self.revision = revision
            self.peer = peer
            self.outgoing = outgoing
            self.text = text
            self.date = date
            self.sender = sender
            self.queued = queued
            self.failed = failed
        }
    }

    public var revision: UInt64
    public var conversation: ConversationID
    public var id: String
    public var author: ParticipantID
    public var turn: IdempotencyKey?
    public var answers: [MessageID]
    public var threadRoot: MessageID?
    public var messages: [Message]

    public init(conversation: ConversationID, id: String, author: ParticipantID, turn: IdempotencyKey?,
                answers: [MessageID], threadRoot: MessageID? = nil, revision: UInt64 = 0, messages: [Message]) {
        self.revision = revision
        self.conversation = conversation
        self.id = id
        self.author = author
        self.turn = turn
        self.answers = answers
        self.threadRoot = threadRoot
        self.messages = messages
    }
}
