public import Foundation

/// Retired Cloud GitHub picker requests; retains local GitHub folder/checkout compatibility helpers.
public nonisolated enum AgentPaneGitHubRequest: Equatable, Sendable {
    case status
    case connect(repo: String?)
    case connectAccount
    case repos(query: String?)
    case checkout(repo: String, candidates: [String], key: String)
    case cloneURL(url: String, key: String)

    public static let methods: Set<String> = ["github.status", "github.connect", "github.repos", "github.checkout", "github.repos.checkout", "github.clone"]

    public var method: String {
        switch self {
        case .status: "github.status"
        case .connect, .connectAccount: "github.connect"
        case .repos: "github.repos"
        case .checkout: "github.repos.checkout"
        case .cloneURL: "github.clone"
        }
    }

    public init?(method: String, params: [String: Any]?) {
        switch method {
        case "github.status": self = .status
        case "github.connect": self = .connect(repo: params?["repo"] as? String)
        case "github.repos": self = .repos(query: params?["query"] as? String)
        case "github.checkout", "github.repos.checkout":
            guard let repo = params?["repo"] as? String, !repo.isEmpty else { return nil }
            let candidates = params?["candidates"] as? [String] ?? []
            let key = params?["idempotency_key"] as? String ?? ""
            self = .checkout(repo: repo, candidates: candidates, key: key)
        case "github.clone":
            guard let url = params?["url"] as? String, !url.isEmpty else { return nil }
            let key = params?["idempotency_key"] as? String ?? ""
            self = .cloneURL(url: url, key: key)
        default: return nil
        }
    }

    @MainActor func reply(_ gitHub: AgentPaneGitHub?, consumeGesture: () -> Bool) async -> [String: Any] {
        AgentPaneReply.failure(code: "unavailable", message: "GitHub Cloud picker is unavailable")
    }
}

@MainActor
public final class AgentPaneGitHub {
    public let sizes = AgentPaneGitHubRepoSizes()
    public var checkout: AgentPaneGitHubCheckout?
    public init() {}
}

public nonisolated enum AgentPaneGitHubFolder {
    public static let cloudOnlyReason = "github_cloud_only"

    public static func isRepository(_ text: String) -> Bool {
        text.hasPrefix("github:")
    }
}
