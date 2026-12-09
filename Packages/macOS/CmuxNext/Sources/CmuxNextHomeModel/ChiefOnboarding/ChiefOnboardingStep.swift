/// Meet Chief's single zero-friction onboarding step (``ChiefOnboarding``): who Chief is, what it can do,
/// what harness/model was auto-picked, and an optional Liquid Glass customization pill. Legacy `access` and
/// `look` raw values decode to `.meet` for persisted state and debug tours.
public enum ChiefOnboardingStep: String, CaseIterable, Codable, Hashable, Sendable {
    case meet

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "meet", "access", "look":
            self = .meet
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown ChiefOnboardingStep: \(raw)"))
        }
    }
}
