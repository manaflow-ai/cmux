public import Foundation

/// Retired Cloud GitHub picker requests; retains local GitHub repository parsing helpers.
public nonisolated enum AgentPaneGitHubRequest: Equatable, Sendable {
    case status
    case connect(repo: String?)
    case connectAccount
    case repos(query: String?)
    case checkout(repo: String, root: String?)

    public static let methods: Set<String> = ["github.status", "github.connect", "github.repos", "github.checkout"]

    public init?(method: String, params: [String: Any]?) {
        switch method {
        case "github.status": self = .status
        case "github.connect": self = .connect(repo: params?["repo"] as? String)
        case "github.repos": self = .repos(query: params?["query"] as? String)
        case "github.checkout":
            guard let repo = params?["repo"] as? String, !repo.isEmpty else { return nil }
            self = .checkout(repo: repo, root: params?["root"] as? String)
        default: return nil
        }
    }

    @MainActor func reply(_ gitHub: AgentPaneGitHub?, gestures: AgentPaneUserGestures) async -> [String: Any] {
        AgentPaneReply.failure(code: "unavailable", message: "GitHub Cloud picker is unavailable")
    }
}

@MainActor
public final class AgentPaneGitHub {
    public let sizes = AgentPaneGitHubRepoSizes()
    public init() {}
}

/// Parses `github:<owner>/<name>` or `https://github.com/<owner>/<name>` strings.
public nonisolated enum AgentPaneGitHubRepository {
    public static func isFullName(_ value: String) -> Bool {
        let parts = value.split(separator: "/")
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
    }

    public static func parse(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("github:") {
            let rest = String(trimmed.dropFirst("github:".count))
            return isFullName(rest) ? rest : nil
        }
        guard let url = URL(string: trimmed),
              let host = url.host?.lowercased(),
              host == "github.com" || host == "www.github.com" else { return nil }
        var path = url.path
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        return isFullName(path) ? path : nil
    }

    public static func isRemoteFolder(_ text: String) -> Bool {
        text.hasPrefix("github:") || text.hasPrefix("git:")
    }
}
