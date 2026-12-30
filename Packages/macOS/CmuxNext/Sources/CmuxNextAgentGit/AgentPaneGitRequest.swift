public import Foundation

/// A read of the chat session's repository that the pane asks for:
/// `git.diff` with `{cwd, scope, include_patch, paths?, context_lines?}`, `git.status` with
/// `{cwd}`, `file.search` with `{cwd or path, query, limit?}`, or
/// `git.worktree.setup` with `{path, since?}` (a new worktree's setup and its
/// output from byte `since`, a decimal string). The App
/// runs it as the session host's resource operation (`git.diff`,
/// `git.status`, `git.files.search`) with `cwd` as its `path`; it reads the
/// repository and changes nothing.
public nonisolated enum AgentPaneGitRequest: Equatable, Sendable {
    case diff(cwd: String, scope: AgentPaneGitScope, includePatch: Bool, options: AgentPaneGitDiffOptions = .init())
    case status(cwd: String)
    /// Files under `cwd` whose path matches `query`, best first.
    case filesSearch(cwd: String, query: String, limit: Int)
    /// One turn's changes: checkpoint `from` against `to`, or the working tree.
    case checkpointDiff(cwd: String, from: String, to: String?, includePatch: Bool, options: AgentPaneGitDiffOptions = .init())
    /// A worktree's setup: its state, port and output from byte `since`.
    case worktreeSetup(cwd: String, since: String?)
    /// Local and remote branches plus suggested comparison bases (`git.branches`).
    case branches(cwd: String, limit: Int? = nil)

    /// The longest query the session host takes, in characters.
    public static let maximumQueryLength = 256
    /// The session host's default and largest result counts.
    public static let defaultSearchLimit = 50
    public static let maximumSearchLimit = 200

    /// The session host's operation.
    public var operation: String {
        switch self {
        case .diff: "git.diff"
        case .status: "git.status"
        case .filesSearch: "git.files.search"
        case .checkpointDiff: "git.checkpoint.diff"
        case .worktreeSetup: "git.worktree.setup"
        case .branches: "git.branches"
        }
    }

    /// Daemon capability required before sending this read; nil when every supported host serves it.
    public var requiredCapability: String? {
        switch self {
        case .branches: "git-branches-v1"
        default: nil
        }
    }

    /// The session's folder. Absolute: the session host would resolve a
    /// relative path against its own directory, not the chat's.
    public var cwd: String {
        switch self {
        case .diff(let cwd, _, _, _), .status(let cwd), .filesSearch(let cwd, _, _), .checkpointDiff(let cwd, _, _, _, _),
             .worktreeSetup(let cwd, _), .branches(let cwd, _): cwd
        }
    }

    /// A checkpoint id as the session host mints them: 1 to 128 visible ASCII characters.
    package static func isCheckpointId(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    /// Nil unless `method` is one of the five and `params` name an absolute
    /// folder (and, for a diff, one of the five scopes; for a search, a
    /// query of at most ``maximumQueryLength`` characters and a limit from 1
    /// to ``maximumSearchLimit``; for a setup, a `since` of decimal digits).
    /// A search or a setup names its folder as `cwd` or `path`.
    package init?(method: String, params: [String: Any]?) {
        let folder = params?["cwd"] ?? (["file.search", "git.worktree.setup"].contains(method) ? params?["path"] : nil)
        guard let cwd = folder as? String, cwd.hasPrefix("/"), !cwd.contains("\u{0}") else { return nil }
        switch method {
        case "git.checkpoint.diff":
            guard let from = params?["from"] as? String, Self.isCheckpointId(from) else { return nil }
            // A `to` that is present but not an id is refused: dropping it would
            // compare with the working tree, which is another read.
            let to: String?
            switch params?["to"] {
            case nil, is NSNull: to = nil
            case let id as String where Self.isCheckpointId(id): to = id
            default: return nil
            }
            guard let options = AgentPaneGitDiffOptions(params: params) else { return nil }
            self = .checkpointDiff(cwd: cwd, from: from, to: to, includePatch: params?["include_patch"] as? Bool ?? false,
                                   options: options)
        case "file.search":
            guard let query = params?["query"] as? String, query.count <= Self.maximumQueryLength,
                  !query.contains("\u{0}") else { return nil }
            let limit: Int
            switch params?["limit"] {
            case nil, is NSNull: limit = Self.defaultSearchLimit
            case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
                guard let exact = Int(exactly: number.doubleValue),
                      (1...Self.maximumSearchLimit).contains(exact) else { return nil }
                limit = exact
            default: return nil
            }
            self = .filesSearch(cwd: cwd, query: query, limit: limit)
        case "git.diff":
            guard let raw = params?["scope"] as? String, let scope = AgentPaneGitScope(rawValue: raw) else { return nil }
            guard let options = AgentPaneGitDiffOptions(params: params) else { return nil }
            self = .diff(cwd: cwd, scope: scope, includePatch: params?["include_patch"] as? Bool ?? false, options: options)
        case "git.status":
            self = .status(cwd: cwd)
        case "git.worktree.setup":
            switch params?["since"] {
            case nil, is NSNull: self = .worktreeSetup(cwd: cwd, since: nil)
            case let since as String where (1...20).contains(since.utf8.count) && since.utf8.allSatisfy({ (0x30...0x39).contains($0) }):
                self = .worktreeSetup(cwd: cwd, since: since)
            default: return nil
            }
        default:
            return nil
        }
    }
}

/// Why a git read failed, as the page gets it in `{ok: false, error}`.
/// With origin ``Origin/sessionHost`` the session host answered with a
/// resource error, and `code`, `details` and `retryable` are that error
/// verbatim. With ``Origin/native`` the request got no answer, and `code` is
/// one of the native codes below. The page always shows the localized
/// `agentPane.error.git` text.
public nonisolated struct AgentPaneGitFailure: Error, Equatable, Sendable {
    public nonisolated enum Origin: String, Equatable, Sendable {
        case sessionHost = "session_host"
        case native
    }

    /// The session host's code (`operation.failed`, `resource.not_found`,
    /// `selector.*`, …) or a native one.
    public let code: String
    /// The session host's `details` as JSON text (any JSON value), nil when
    /// it sent none.
    public let details: Data?
    public let retryable: Bool?
    public let origin: Origin

    public init(code: String, details: Data?, retryable: Bool?, origin: Origin) {
        self.code = code
        self.details = details
        self.retryable = retryable
        self.origin = origin
    }

    private init(native code: String) {
        self.init(code: code, details: nil, retryable: nil, origin: .native)
    }

    /// Definitely not sent: no connection to the session host.
    public static let notConnected = AgentPaneGitFailure(native: "native.not_connected")
    /// May have been sent: no reply in time, or the connection closed while
    /// the request was pending.
    public static let timedOut = AgentPaneGitFailure(native: "native.timed_out")
    /// The page bridge refused the request's params; never sent.
    public static let invalidRequest = AgentPaneGitFailure(native: "native.invalid_request")
    /// Anything else, such as a result that is not JSON.
    public static let failed = AgentPaneGitFailure(native: "native.failed")
    /// The session host is older than the operation; never sent.
    public static let unsupported = AgentPaneGitFailure(native: "native.unsupported")
    /// A commit or push for a pane with no session, or whose session has no
    /// folder on this Mac (another machine's chat); never sent.
    public static let noSessionFolder = AgentPaneGitFailure(native: "native.no_session_folder")
    /// A commit or push built on a status read for another session than the
    /// pane's; never sent.
    public static let sessionChanged = AgentPaneGitFailure(native: "native.session_changed")
}
