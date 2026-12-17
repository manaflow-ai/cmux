public import CmuxNextDesignTokens

/// ``HomeTunables/surfaceStyle``'s choices: how the Chief page draws its five glass surfaces (the list
/// panel, the chat header, the round buttons, the message box, the agent pill card). A design
/// prototype (Aziz, 2026-12-16): the alternatives must not use glass at all, each on its own axis.
/// `glass` is today's look; the others draw no glass, no blur and no translucency.
public nonisolated enum HomeSurfaceChoice: String, Sendable, CaseIterable, TunableChoice {
    /// Today's look: Messages' Liquid Glass panel, header band, buttons, field and menu card.
    case glass
    /// Tone, not translucency: each surface an opaque step of the window colour; no lines, no shadow.
    case solid
    /// Line, not fill: one surface, the window; every part drawn with a one-pixel hairline.
    case outline
    /// No chrome: no fills, lines or shadows; space, weight and the accent carry every state.
    case flat
    /// Depth, not blur: the window drops back a tone and each surface is an opaque card on a shadow.
    case elevated

    public var tunableTitle: String {
        switch self {
        case .glass: "Glass (current)"
        case .solid: "1. Solid: tone steps"
        case .outline: "2. Outline: hairlines"
        case .flat: "3. Flat: no chrome"
        case .elevated: "4. Elevated: cards on shadow"
        }
    }

    /// Whether this choice draws any glass (only today's look does).
    public var usesGlass: Bool { self == .glass }
}
