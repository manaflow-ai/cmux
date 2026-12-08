import Foundation

extension DevSwitch {
    /// Inline App Store rating prompt shown at the end of a completed agent GUI response
    /// (`AppRatingPromptStore`): `auto` enforces the production install-age, response-count, and
    /// long-cooldown rules; `always` shows on the next completed response (until rated); `off`
    /// suppresses it. Release builds always use `auto`.
    public static let ratingPrompt = DevSwitch("chat.ratingPrompt", title: "Chat: App Store Rating Prompt", default: "auto", [
        "auto": "Auto (production rules)",
        "always": "Always (next response)",
        "off": "Off",
    ])
}
