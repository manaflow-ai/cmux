/// Where a new terminal opens beside a Cloud chat, and its wait for a waking machine, asked of Rust over the app FFI
/// (cmux-window-rules `new_terminal`, whose tests hold the cases). Leo, 2026-12-01: "a new terminal would be inside that VM".
public nonisolated struct NewTerminalRules: Sendable {
    public init() {}

    /// What the app knows when a new terminal is asked for in a pane.
    public nonisolated struct Facts: Encodable, Equatable, Sendable {
        /// The person asked for this Mac (New Terminal Tab on This Mac, `--on-this-mac`).
        public var onThisMac: Bool
        /// `newTerminal.opensOnChatMachine`.
        public var opensOnChatMachine: Bool
        /// The pane's own session is this Mac's.
        public var paneOnThisMac: Bool
        /// The selected tab shows another machine's terminal: that machine.
        public var selectedMachine: String?
        /// The Cloud machine the workspace's chat runs on.
        public var chatMachine: String?

        public init(onThisMac: Bool, opensOnChatMachine: Bool, paneOnThisMac: Bool, selectedMachine: String?, chatMachine: String?) {
            self.onThisMac = onThisMac
            self.opensOnChatMachine = opensOnChatMachine
            self.paneOnThisMac = paneOnThisMac
            self.selectedMachine = selectedMachine
            self.chatMachine = chatMachine
        }
    }

    /// Where the new terminal runs.
    public nonisolated enum Place: Equatable, Sendable {
        /// A plain tab of the pane's own session.
        case pane
        /// A terminal tab of this pane that runs on `machine`; `chat`: the chat's machine (the agent's folder).
        case machine(String, chat: Bool)
        /// A terminal tab that runs on this Mac, inside a Cloud machine's workspace.
        case thisMac
    }

    /// Where a new terminal in a pane runs; nil when the rule does not answer.
    public func place(_ facts: Facts) -> Place? {
        struct Reply: Decodable { var place: String, machine: String?, chat: Bool? }
        guard let reply = WindowRules().call("window_remote_new_terminal", facts, as: Reply.self) else { return nil }
        switch reply.place {
        case "machine": return reply.machine.map { .machine($0, chat: reply.chat == true) }
        case "thisMac": return .thisMac
        default: return .pane
        }
    }

    /// What a terminal waiting on a Cloud machine sees.
    public nonisolated struct WakeFacts: Encodable, Equatable, Sendable {
        public var answers: Bool, paused: Bool, waking: Bool, refused: Bool, gone: Bool
        public var elapsedMs: UInt64

        public init(answers: Bool, paused: Bool, waking: Bool, refused: Bool, gone: Bool, elapsedMs: UInt64) {
            (self.answers, self.paused, self.waking, self.refused, self.gone, self.elapsedMs) = (answers, paused, waking, refused, gone, elapsedMs)
        }
    }

    /// What the waiting terminal does next.
    public nonisolated enum WakeStep: Equatable, Sendable {
        case open, resume, connect, wait
        /// Stop: `gone`, `refused` or `timedOut`.
        case giveUp(String)
    }

    /// One step of a terminal's wait for its Cloud machine; nil when the rule does not answer.
    public func wake(_ facts: WakeFacts) -> WakeStep? {
        struct Reply: Decodable { var step: String, reason: String? }
        guard let reply = WindowRules().call("window_remote_new_terminal_wake", facts, as: Reply.self) else { return nil }
        switch reply.step {
        case "open": return .open
        case "resume": return .resume
        case "connect": return .connect
        case "wait": return .wait
        default: return .giveUp(reply.reason ?? "timedOut")
        }
    }
}
