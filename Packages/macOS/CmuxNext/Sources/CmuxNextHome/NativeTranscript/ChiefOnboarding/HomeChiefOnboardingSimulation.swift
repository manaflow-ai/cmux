/// What Meet Chief previews in a DEV build (the dev bar's Simulate menu): this Mac as it is, or one of the startup
/// check's outcomes, shown without writing the person's real Chief settings.
public enum HomeChiefOnboardingSimulation: String, CaseIterable, Sendable, Identifiable {
    case live
    case checking
    case claude
    case antigravity
    case codex
    /// A clean Mac: none of Claude Code, Antigravity or Codex installed.
    case cleanMissing
    /// A clean Mac: all three installed, none signed in.
    case cleanSignedOut

    public var id: String { rawValue }

    /// The menu's title.
    public var title: String {
        switch self {
        case .live: "Live"
        case .checking: "Checking…"
        case .claude: "Claude ready"
        case .antigravity: "Antigravity only"
        case .codex: "Codex only"
        case .cleanMissing: "Clean Mac (nothing installed)"
        case .cleanSignedOut: "Clean Mac (signed out)"
        }
    }
}
