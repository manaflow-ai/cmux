/// What Meet Chief found on this Mac at startup: which of the harnesses a Chief can run on are installed and signed
/// in (`_acpmux/harness/health`: no Keychain prompt, no chat turn), each with where its credential comes from and
/// the endpoint its turns go to, and the one Chief runs on by default (Claude, then Antigravity, then Codex).
public struct HomeChiefOnboardingSetup: Sendable, Equatable {
    /// How far the startup check is.
    public enum Phase: Sendable, Equatable {
        /// The check runs.
        case checking
        /// A harness is connected; ``HomeChiefOnboardingSetup/winner`` names it.
        case ready
        /// None of Claude, Antigravity and Codex is signed in: Chief offers Particle-1 and the sign-ins.
        case clean
        /// The check itself could not run (``HomeChiefOnboardingSetup/failures`` says why): Chief offers a retry.
        case failed
    }

    /// One harness as the check found it.
    public struct Connection: Sendable, Equatable, Identifiable {
        public enum Status: Sendable, Equatable {
            /// Installed, and nothing says it is signed out.
            case ready
            case signedOut
            case expired
            /// Not on this Mac.
            case missing
        }

        /// The acpmux harness id.
        public var id: String
        public var status: Status
        /// Where the credential comes from ("Claude subscription"); never a secret.
        public var account: String?
        /// The host the turns go to ("api.anthropic.com").
        public var endpoint: String?

        public init(id: String, status: Status, account: String? = nil, endpoint: String? = nil) {
            self.id = id
            self.status = status
            self.account = account
            self.endpoint = endpoint
        }

        public var isReady: Bool { status == .ready }
    }

    public var phase: Phase
    public var connections: [Connection]
    /// The harness Chief runs on by default, nil while checking or on a clean Mac.
    public var winner: String?
    /// The default's model as Chief names it ("Claude Opus 5.5"); nil: the engine's own title.
    public var winnerModel: String?
    /// The default's model id (``winnerModel`` names it); nil: the harness's own default.
    public var winnerModelID: String?
    /// A DEV preview, not this Mac's own answer.
    public var simulated: Bool
    /// What stops an agent, or the check, from working, in the order Meet Chief shows them; each is a card in the
    /// chat with a prompt that fixes it.
    public var failures: [HomeChiefSetupFailure] = []
    /// A retry is under way: the failures stay as they are until it answers.
    public var rechecking = false

    public init(phase: Phase, connections: [Connection] = [], winner: String? = nil, winnerModel: String? = nil, winnerModelID: String? = nil,
                simulated: Bool = false) {
        self.phase = phase
        self.connections = connections
        self.winner = winner
        self.winnerModel = winnerModel
        self.winnerModelID = winnerModelID
        self.simulated = simulated
    }

    /// The check has not answered yet.
    public static let checking = HomeChiefOnboardingSetup(phase: .checking)

    /// What the check found for harness `id`, nil when it did not look at it.
    public func connection(_ id: String?) -> Connection? {
        guard let id else { return nil }
        return connections.first { $0.id == id }
    }
}

/// The startup states the DEV bar previews (``HomeChiefOnboardingAction/simulate(_:)``); `live` is this Mac's own.
public enum HomeChiefOnboardingSimulation: String, CaseIterable, Sendable, Identifiable {
    case live, checking, claude, antigravity, codex
    /// A Mac with none of Claude Code, Antigravity and Codex installed (no CLI on the PATH): every row offers Install.
    case cleanMissing
    /// A Mac with the three installed and none signed in: every row offers Sign in.
    case cleanSignedOut
    /// Claude Code's sign-in is past its end.
    case authExpired
    /// Antigravity's CLI is older than cmux can drive.
    case oldVersion
    /// The daemon's socket refuses the check.
    case daemonRefused
    /// Claude Code cannot reach its provider (offline, or a proxy blocks it).
    case offline
    /// Claude Code's account is at its usage limit.
    case usageLimit
    /// Claude Code's provider is rate limiting it.
    case rateLimited
    /// Claude Code answers the model probe with no models.
    case noModels
    /// Claude Code did not start a session within the model probe's time.
    case startTimeout

    public var id: String { rawValue }
    /// A state the preview builds from daemon answers with a fault in them (the health rows, the model catalog or
    /// the call's error), run through the startup check's own rules; the other states are set as values.
    public var isFault: Bool {
        switch self {
        case .live, .checking, .claude, .antigravity, .codex: false
        default: true
        }
    }
}
