import Foundation

/// One toast (R96): a short message at the bottom of a window, with at
/// most one action (Undo, Reopen or a custom one). `CmuxToastCenter` shows
/// it and ends it after `duration`.
public nonisolated struct CmuxToast: Equatable, Sendable {
    public nonisolated struct Action: Equatable, Sendable {
        public var title: String
        /// Cmd-Z runs it while the toast shows and the focused responder
        /// has nothing of its own to undo.
        public var isUndo: Bool
        /// The button shows the toast in full where it is, and hides it again: the whole message
        /// (no line limit) and its `detail` under it, selectable. It never ends the toast or runs
        /// the handle's `onAction`; nothing opens elsewhere (Leo 2026-10-29: "the FUCKING details
        /// are FUCKING STUPID BECAUSE IT TAKES YOU TO FUCKING SETTINGS????").
        public var revealsDetails: Bool

        public init(title: String, isUndo: Bool = false, revealsDetails: Bool = false) {
            self.title = title
            self.isUndo = isUndo
            self.revealsDetails = revealsDetails
        }

        public static func undo(_ title: String = CmuxToastStrings.undo) -> Action { Action(title: title, isUndo: true) }
        public static func reopen(_ title: String = CmuxToastStrings.reopen) -> Action { Action(title: title) }
        /// Details: the toast shows its details in place (``revealsDetails``).
        public static func details(_ title: String) -> Action { Action(title: title, revealsDetails: true) }
    }

    /// The id of a refused action's toast: one refusal (a close the daemon refused, a split with no
    /// room) replaces the last, so one failure never shows twice.
    public static let refusalID = "refusal"

    /// A new toast with the same id replaces the one showing.
    public var id: String
    /// What Don't Show Again hides (``CmuxToastNeverShowStore``): every toast of this kind. The id
    /// by default; a toast whose id carries a path or a session names the kind without it, so one
    /// click hides every copy.
    public var kind: String
    public var message: String
    /// More about the message, shown in a tooltip when the pointer is on the
    /// message (and read by VoiceOver as the toast's help); nil: none.
    /// Keeps the toast short when the details are long (which subagents
    /// could not be stopped, and why).
    public var detail: String?
    public var action: Action?
    /// A prompt's second choice (Later, Show Crash Log), drawn before ``action`` as the quieter
    /// one; it runs the handle's `onSecondaryAction` and ends the toast. Nil on a toast.
    public var secondaryAction: Action?
    public var duration: Duration
    /// How things went (``CmuxToastTone``), which styles that mark it show. A refusal is an error.
    public var tone: CmuxToastTone
    /// The style this toast draws in whatever the pick is (the Toast Playground's Fire it); nil: the
    /// picked style (``CmuxToastStyleStore``).
    public var style: CmuxToastStyle?
    /// Shown in one window at a time: showing it in another window ends the one showing, which
    /// the same id replaces only within its window. A long run's working toast (Moving to Cloud,
    /// ``untilClosed``) whose result shows after the person switched windows ends with it.
    public var oneWindow: Bool
    /// Says how a run is going (Moving to Cloud, its step and about how long is left), shown again under
    /// its id as the run goes on. Once the person closes one, later working toasts under that id stay
    /// closed until one that is not working (the run's result) shows, or ``CmuxToastCenter/close(id:)``.
    public var working: Bool
    /// The toast shows for exactly ``duration``: it echoes a live change (a zoom percent, a density
    /// level) and would linger past it. Every other toast shows longer (``CmuxToastTuning``).
    public var keepsDuration: Bool

    /// A duration that never times out: the toast stays until its action or close button
    /// (the server-update prompt, which asks for a decision).
    public static let untilClosed: Duration = .zero

    public init(id: String, kind: String? = nil, message: String, detail: String? = nil, action: Action? = nil,
                secondaryAction: Action? = nil, duration: Duration = .seconds(6), tone: CmuxToastTone? = nil,
                oneWindow: Bool = false, keepsDuration: Bool = false, style: CmuxToastStyle? = nil,
                working: Bool = false) {
        self.id = id
        self.secondaryAction = secondaryAction
        self.tone = tone ?? (id == Self.refusalID ? .error : .neutral)
        self.style = style
        self.kind = kind ?? id
        self.keepsDuration = keepsDuration
        self.oneWindow = oneWindow
        self.working = working
        self.message = message
        self.detail = detail?.isEmpty == false ? detail : nil
        self.action = action
        self.duration = duration
    }
}

extension CmuxToast {
    /// Whether the toast offers Don't Show Again: it ends on its own and is a notice (no action, or only
    /// Details). An Undo, Retry or Replace is the person's way back or forward, and a toast that waits
    /// (``untilClosed``) or offers two choices asks for an answer; hiding either for good would take that away.
    public var offersNeverShow: Bool {
        duration != Self.untilClosed && secondaryAction == nil && (action == nil || action?.revealsDetails == true)
    }
}

/// Why a toast ended.
public nonisolated enum CmuxToastDismissReason: String, Equatable, Sendable {
    /// Its time ran out.
    case timeout
    /// The close button, `dismiss()`, or its window closed.
    case closed
    /// A newer toast took its place (same id, or a fourth toast).
    case replaced
    /// Its action ran.
    case action
}

/// Which toasts a window shows: at most `limit`, oldest first. Rust keeps the rules (`toast.stackPush`,
/// `toast.stackRemove`); this holds the state between calls.
public nonisolated struct CmuxToastStack: Equatable, Sendable {
    public static let limit = 3
    /// The window's toasts, oldest first.
    public var serials: [Int] { state.serials }
    /// The newest toast whose action is an undo.
    public private(set) var newestUndo: Int?
    private var state = State()

    /// The stack as Rust keeps it (`ToastStack`): serials, serial-to-id pairs, the undo toasts.
    private nonisolated struct State: Codable, Equatable, Sendable {
        var serials: [Int] = []
        var ids: [Pair] = []
        var undo: [Int] = []
    }

    /// A `[serial, id]` pair.
    private nonisolated struct Pair: Codable, Equatable, Sendable {
        let serial: Int
        let id: String

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            serial = try container.decode(Int.self)
            id = try container.decode(String.self)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(serial)
            try container.encode(id)
        }
    }

    public init() {}

    /// Adds toast `serial`; returns the serials it replaces (same id, then
    /// the oldest over the limit). With `keepsSlot` it takes the slot of the toast with its id (a working
    /// toast's result, ``CmuxToastTone/working``) instead of resting newest.
    public mutating func push(serial: Int, id: String, undo isUndo: Bool, keepsSlot: Bool = false) -> [Int] {
        struct Request: Encodable {
            let stack: State, serial: Int, id: String, undo: Bool, keepsSlot: Bool
        }
        struct Reply: Decodable {
            let stack: State, removed: [Int], newestUndo: Int?
        }
        let reply = DesignCore.value(
            "toast.stackPush", Request(stack: state, serial: serial, id: id, undo: isUndo, keepsSlot: keepsSlot),
            else: Reply(stack: state, removed: [], newestUndo: newestUndo))
        state = reply.stack
        newestUndo = reply.newestUndo
        return reply.removed
    }

    public mutating func remove(_ serial: Int) {
        struct Request: Encodable { let stack: State, serial: Int }
        struct Reply: Decodable { let stack: State, newestUndo: Int? }
        let reply = DesignCore.value("toast.stackRemove", Request(stack: state, serial: serial), else: Reply(stack: state, newestUndo: newestUndo))
        state = reply.stack
        newestUndo = reply.newestUndo
    }
}
