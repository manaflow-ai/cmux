public import CmuxNextControl
public import Foundation

/// Who asked to add a helper, as the approval card names them.
public nonisolated enum RemoteLayerApprovalRequester: Equatable, Sendable {
    /// The person, in a pane: Choose Helper, Add, Start.
    case person
    /// A program the kernel shows was started inside a cmux terminal (an agent), by its name.
    case insideCmux(String)
    /// A command at a cmux terminal's shell: no program but shells and cmux between it and cmux.
    case cmuxTerminal
    /// A program started outside cmux, by its name.
    case outsideCmux(String)
}

/// The person's answer to the approval card.
public nonisolated enum RemoteLayerApprovalAnswer: String, Sendable {
    case added
    case declined
    /// Declined less than ``RemoteLayerApprovalPrompt/declineMemory`` ago: refused without asking again.
    case declinedRecently = "declined_recently"
    case timedOut = "timed_out"
    /// The asker went away before the person answered (its tab closed, its request ended): the card goes, nothing is
    /// shown or added, and nothing is remembered as a decline.
    case withdrawn

    /// The refusal's code for a caller: a repeat of a decline is a decline.
    public var code: String { self == .declinedRecently ? Self.declined.rawValue : rawValue }
}

/// One question for the approval card: add this code, show this changed code of a helper already added, show a
/// helper already added whose code is not sealed this one time, or let a helper already added take cmux's shortcuts.
public nonisolated struct RemoteLayerApprovalRequest: Equatable, Sendable {
    public var signer: RemoteLayerHelperSigner
    public var name: String
    /// A helper the person added, in other code.
    public var changed: Bool
    /// A helper the person added, whose code is not sealed (``RemoteLayerCode/sealed``): the answer holds for one start
    /// and adds nothing.
    public var once: Bool
    /// A helper the person added: whether it may take cmux's shortcuts while its pane has the keyboard
    /// (``RemoteLayerApprovalPrompt/shortcutsSpec(_:)``). The answer adds no helper.
    public var shortcuts = false
    public var requester: RemoteLayerApprovalRequester
    /// The app's icon as PNG, nil for a bare executable.
    public var icon: Data?
    /// What the helper asks to use of cmux itself, which the answer grants: the card says so in one more sentence.
    public var access: ControlHelperAccess?
    /// A helper already added asks for `access`: the answer changes its level and nothing else.
    public var widening: Bool

    /// What a program's repeat of a declined question is told by (``RemoteLayerApprovalPrompt/declineMemory``): the code,
    /// and for the shortcuts question that it was that one.
    var declineKey: String { shortcuts ? signer.cdhash + "/shortcuts" : signer.cdhash }

    public init(signer: RemoteLayerHelperSigner, name: String, changed: Bool, once: Bool = false, requester: RemoteLayerApprovalRequester,
                icon: Data?, access: ControlHelperAccess? = nil, widening: Bool = false) {
        self.access = access
        self.widening = widening
        self.signer = signer
        self.name = name
        self.changed = changed
        self.once = once
        self.requester = requester
        self.icon = icon
    }
}
