public import Foundation

/// What a Safe Browsing list says a URL is.
public nonisolated enum SafeBrowsingThreat: String, CaseIterable, Hashable, Sendable {
    case malware = "MALWARE"
    case socialEngineering = "SOCIAL_ENGINEERING"
    case unwantedSoftware = "UNWANTED_SOFTWARE"
    case potentiallyHarmfulApplication = "POTENTIALLY_HARMFUL_APPLICATION"

    /// Which matters most when one URL is on several lists: the warning
    /// names the worst (Chrome's order).
    var severity: Int {
        switch self {
        case .malware: 3
        case .socialEngineering: 2
        case .unwantedSoftware: 1
        case .potentiallyHarmfulApplication: 0
        }
    }

    /// The Web Risk names of the lists cmux asks for.
    nonisolated static let webRiskTypes = ["MALWARE", "SOCIAL_ENGINEERING", "UNWANTED_SOFTWARE", "SOCIAL_ENGINEERING_EXTENDED_COVERAGE"]

    nonisolated init?(webRisk name: String) {
        switch name {
        case "MALWARE": self = .malware
        case "SOCIAL_ENGINEERING", "SOCIAL_ENGINEERING_EXTENDED_COVERAGE": self = .socialEngineering
        case "UNWANTED_SOFTWARE": self = .unwantedSoftware
        default: return nil
        }
    }
}

/// One full hash a server matched, with the lists it is on.
public nonisolated struct SafeBrowsingMatch: Hashable, Sendable {
    public var fullHash: Data
    public var threats: Set<SafeBrowsingThreat>
    /// The threat applies to frames only (v5 `FRAME_ONLY`): a top-level
    /// page with this hash is not blocked.
    public var frameOnly: Bool

    public init(fullHash: Data, threats: Set<SafeBrowsingThreat>, frameOnly: Bool = false) {
        self.fullHash = fullHash
        self.threats = threats
        self.frameOnly = frameOnly
    }
}

/// The answer for a set of 4-byte hash prefixes: the full hashes on a list
/// and how long the answer holds for every prefix asked (the ones without a
/// match included).
public nonisolated struct SafeBrowsingSearchResult: Sendable {
    public var matches: [SafeBrowsingMatch]
    public var cacheDuration: Duration

    public init(matches: [SafeBrowsingMatch], cacheDuration: Duration) {
        self.matches = matches
        self.cacheDuration = cacheDuration
    }
}
