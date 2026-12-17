public import CmuxNextDesignTokens

/// ``HomeTunables/frame``'s choices: the Chief page's whole frame around the conversation (the list,
/// the header, the top buttons, the page and how the chat sits in it), each on its own axis. A design
/// prototype (Aziz, 2026-12-17: "a full redesign of the chief frame barring the conversation UX
/// itself"); the bubbles and the message box keep their behaviour in every frame. None uses glass:
/// each frame but ``messages`` draws its buttons, message box and cards in one opaque look.
public nonisolated enum HomeFrameChoice: String, Sendable, CaseIterable, TunableChoice {
    /// Today's frame: the floating list panel, the centred avatar and "Chief >" pill over the chat.
    case messages
    /// Structure: one opaque toolbar across the chat (buttons, then the Chief's avatar, name and
    /// where it runs, left-aligned, over a hairline); the list is a flush sidebar edge to edge.
    case toolbar
    /// Navigation: the chats are a permanent avatar rail at the left, never folded; the header is
    /// only the name, centred and quiet, because the rail already shows who is open.
    case rail
    /// Containment: the page drops back a tone and the chat is a card on it; the list is a second
    /// card; the Chief's name is the page's title on the canvas above the chat card.
    case canvas
    /// Reduction: no header band and no avatar; a quiet name on the window's top line, and the
    /// transcript held to a reading column in the middle of the page.
    case focus

    public var tunableTitle: String {
        switch self {
        case .messages: "Messages (current)"
        case .toolbar: "A. Toolbar: one bar, flush list"
        case .rail: "B. Rail: chats always at the left"
        case .canvas: "C. Canvas: chat as a card"
        case .focus: "D. Focus: no header, reading column"
        }
    }

    /// The opaque look this frame draws its buttons, message box and cards in; nil keeps the
    /// Chief surfaces choice (``HomeTunables/surfaceStyle``).
    public var look: HomeSurfaceChoice? {
        switch self {
        case .messages: nil
        case .toolbar: .flat
        case .rail: .solid
        case .canvas: .elevated
        case .focus: .flat
        }
    }

    /// Whether the chat's own header (the centred avatar and name pill) shows.
    public var showsChatHeader: Bool { self == .messages }

    /// Whether the conversation list can show at all in this frame, whatever ``HomeTunables/topLeftButtons`` says.
    public var offersList: Bool { self != .messages }
}

nonisolated extension HomeTunables {
    /// The Chief page's frame (``HomeFrameChoice``), switched live in every open Home.
    public static let frame = Tunable<HomeFrameChoice>.choice(
        "home.frame", section, "Chief frame",
        help: "The Chief page's frame around the conversation: Messages (today's), Toolbar (one bar and a flush list), Rail (chats always at the left), Canvas (the chat as a card on the page) or Focus (no header, a reading column). The messages and the message box work the same in each. Changes every open Home at once.",
        default: .messages, code: "HomeTunables.frame")

    /// The look the Chief page draws its surfaces in now: the frame's own, else the Chief surfaces choice.
    public static func chiefSurface(in store: TunableStore = .shared) -> HomeSurfaceChoice {
        frame.value(in: store).look ?? surfaceStyle.value(in: store)
    }
}
