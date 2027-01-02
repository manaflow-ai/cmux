import Foundation

/// A scope of `git.diff` on the session host (cmux-tui `GitDiffScope`).
public nonisolated enum AgentPaneGitScope: String, CaseIterable, Equatable, Sendable {
    case uncommitted
    case unstaged
    case staged
    case committed
    case branch
}

/// Which files a diff covers and how much unchanged text its patches carry: the changes view's
/// Show more lines (cx-ncc.85) asks for one file with enough context to hold the whole file.
/// Empty `paths` is every changed file; nil `contextLines` is git's default.
public nonisolated struct AgentPaneGitDiffOptions: Equatable, Sendable {
    public var paths: [String]
    public var contextLines: Int?
    /// Explicit base ref for `scope: "branch"` diffs (nil uses the repository's default base).
    public var base: String?

    public init(paths: [String] = [], contextLines: Int? = nil, base: String? = nil) {
        self.paths = paths
        self.contextLines = contextLines
        self.base = base
    }

    /// The session host's limits.
    public static let maximumPaths = 256
    public static let maximumContextLines = 1_000_000

    /// Nil when `params` name paths or a count the session host would refuse: a path that is not
    /// relative to the repository and inside it, or a count outside 0 to ``maximumContextLines``.
    package init?(params: [String: Any]?) {
        var options = AgentPaneGitDiffOptions()
        switch params?["paths"] {
        case nil, is NSNull: break
        case let list as [Any]:
            guard (1...Self.maximumPaths).contains(list.count) else { return nil }
            for entry in list {
                guard let path = entry as? String, Self.isInside(path) else { return nil }
                options.paths.append(path)
            }
        default: return nil
        }
        switch params?["context_lines"] {
        case nil, is NSNull: break
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            guard let exact = Int(exactly: number.doubleValue), (0...Self.maximumContextLines).contains(exact) else { return nil }
            options.contextLines = exact
        default: return nil
        }
        self = options
    }

    /// A non-empty path relative to the repository that stays inside it.
    package static func isInside(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\u{0}")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != ".." && !$0.isEmpty }
    }
}
