public import Foundation

/// One thing the startup check found that stops a coding agent from running Chief's turns (or the check itself from
/// running), as the daemon reported it: a value with the detected facts, so Meet Chief can say it in one sentence,
/// show the facts, and write a prompt the person pastes into their own coding agent to fix it
/// (``HomeChiefFixPrompt``). It holds no secret: the daemon's health rows carry none.
public struct HomeChiefSetupFailure: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        /// The agent's program is not on this Mac (not on the PATH the daemon searches).
        case notFound
        /// Installed, and it says nobody is signed in.
        case signedOut
        /// Installed, and its sign-in is past its end.
        case expired
        /// Installed, and it could not reach its provider (offline, or a proxy blocks it).
        case providerUnreachable
        /// Installed, and `--version` failed, printed nothing or did not finish.
        case versionCheckFailed
        /// Installed, and older than cmux can drive.
        case tooOld
        /// The agent answered the model probe with no models, or with an error that names no other class.
        case modelsUnavailable
        /// The agent's account is at its usage limit.
        case usageLimit
        /// The provider is rate limiting the agent now.
        case rateLimited
        /// The agent did not start a session within the probe's time.
        case startTimedOut
        /// The daemon did not answer at all (its socket refused or is gone).
        case daemonUnreachable
        /// The daemon took longer than the check waits.
        case checkTimedOut
        /// The check failed in a way that names no other class.
        case checkFailed
    }

    public var kind: Kind
    /// The agent's acpmux id; nil when the check itself failed.
    public var harness: String?
    /// The program the daemon looked for ("claude").
    public var program: String?
    public var version: String?
    /// The newest version the daemon knows of.
    public var latest: String?
    public var path: String?
    /// The daemon's own words for what went wrong (its `problem`, `authDetail`, `probeError` or the call's error).
    public var detail: String?
    /// The daemon's sign-in command for the agent.
    public var login: String?
    /// The daemon's update command for the agent.
    public var update: String?
    /// The other agents on this Mac, one line each ("Codex: not installed").
    public var others: [String]
    /// When the daemon looked.
    public var checkedAt: Date?

    public init(kind: Kind, harness: String? = nil, program: String? = nil, version: String? = nil, latest: String? = nil,
                path: String? = nil, detail: String? = nil, login: String? = nil, update: String? = nil, others: [String] = [],
                checkedAt: Date? = nil) {
        self.kind = kind
        self.harness = harness
        self.program = program
        self.version = version
        self.latest = latest
        self.path = path.map { Self.redacted($0) }
        self.detail = detail.map { Self.redacted($0) }
        self.login = login
        self.update = update
        self.others = others
        self.checkedAt = checkedAt
    }

    public var id: String { "\(kind.rawValue).\(harness ?? "check")" }

    /// `text` as the card and the prompt may show it: the home folder reads `~` (no account name), a URL keeps no
    /// user or password, and a value that looks like a key or a token is cut. The daemon's words come from other
    /// programs, so nothing in them is taken on trust.
    public nonisolated static func redacted(_ text: String, home: String = NSHomeDirectory()) -> String {
        var out = text
        if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        let cuts: [(String, String)] = [
            (#"(?i)([a-z][a-z0-9+.-]*://)[^/\s@]+@"#, "$1"),
            (#"(?i)\b(bearer|token|api[_-]?key|authorization|password|secret)(["']?\s*[:=]?\s*["']?)[A-Za-z0-9._~+/=-]{8,}"#, "$1$2[redacted]"),
            (#"\b(sk|pk|rk|ghp|gho|ghs|xox[abprs])[-_][A-Za-z0-9_-]{8,}"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9._-]+"#, "[redacted]"),
        ]
        for (pattern, with) in cuts { out = out.replacingOccurrences(of: pattern, with: with, options: .regularExpression) }
        return out
    }

    /// The facts as the card lists them, most telling first: the program with its version and path, the daemon's
    /// words, then this Mac and the time.
    public func facts(system: String, timeZone: TimeZone = .current) -> [String] {
        var lines: [String] = []
        if let program {
            lines.append(([program, version].compactMap { $0 } + [path ?? "not on PATH"]).joined(separator: " \u{00B7} "))
        }
        if let detail, !detail.isEmpty { lines.append(detail) }
        lines.append(([system] + [checkedAt.map { Self.time($0, timeZone: timeZone) }].compactMap { $0 }).joined(separator: " \u{00B7} "))
        return lines
    }

    /// "2026-12-08 23:51 PST": the check's time with its zone, the same in every language (a fact for a prompt).
    static func time(_ date: Date, timeZone: TimeZone) -> String {
        timeFormatter.timeZone = timeZone
        return timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return formatter
    }()
}
