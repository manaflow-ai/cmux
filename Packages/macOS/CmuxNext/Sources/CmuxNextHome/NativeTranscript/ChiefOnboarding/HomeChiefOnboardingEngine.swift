import CmuxNextHomeModel

/// The harness step's engine as the Chief's brain reports it (`chief.engine.get`): the harnesses offered, the
/// model menu and the efforts, with what each runs on now. A value, so the card holds no engine source; the Home
/// engine fills it (``HomeNativeTranscriptView/showChiefOnboarding(_:)``).
public struct HomeChiefOnboardingEngine: Sendable, Equatable {
    /// One harness card: its acpmux id, its name, and whether it is the one a Chief runs on by default.
    public struct Harness: Sendable, Equatable {
        public var id: String
        public var title: String
        public var isDefault: Bool

        public init(id: String, title: String, isDefault: Bool) {
            self.id = id
            self.title = title
            self.isDefault = isDefault
        }
    }

    /// One row of the model menu: a section header (no value), Default (nil value) or a model.
    public struct Item: Sendable, Equatable {
        public var value: String?
        public var title: String
        public var isHeader: Bool

        public init(value: String?, title: String, isHeader: Bool = false) {
            self.value = value
            self.title = title
            self.isHeader = isHeader
        }
    }

    /// Antigravity's acpmux harness id (acpmux `discover`: `agy` on PATH).
    public static let antigravity = "antigravity"
    /// Particle-1's: acpmux's built-in cmux models harness (`CMUX_MODELS_PROFILE`), which starts on Particle-1.
    public static let particle = "cmux"

    /// The harness cards the step offers, in the lab's order (outputs/2026-12-07-chief-onboarding): Claude (the
    /// default), Codex, Antigravity and Particle-1 (free). A harness this Mac lacks still shows; picking it reports
    /// why it did not take.
    public static var offered: [Harness] {
        [
            Harness(id: ChiefBackend.claude.id, title: ChiefBackend.claude.title, isDefault: true),
            Harness(id: ChiefBackend.codex.id, title: ChiefBackend.codex.title, isDefault: false),
            Harness(id: antigravity, title: HomeChiefOnboardingStrings.antigravity, isDefault: false),
            Harness(id: particle, title: HomeChiefOnboardingStrings.particle, isDefault: false),
        ]
    }

    /// The offered card for the harness `running` runs on: its own, Claude's for a Claude route (`claude-cr`), nil
    /// for none of them.
    public static func card(for running: String) -> String? {
        if offered.contains(where: { $0.id == running }) { return running }
        return running.hasPrefix(ChiefBackend.claude.id) ? ChiefBackend.claude.id : nil
    }

    public var harnesses: [Harness]
    /// The harness the turns run on (one of ``harnesses``' ids), nil while it is none of them.
    public var harness: String?
    public var models: [Item]
    /// The model the popup checks: the picked one, else the row of the model the harness's default runs.
    /// Nil only when no row stands for it (a pinned FFI older than the standing rows: the Default item).
    public var model: String?
    /// Whether ``model`` was chosen, not only the row that stands for the harness's default.
    public var modelChosen: Bool
    /// What the model popup shows: ``model``'s title ("Opus 5.5").
    public var modelTitle: String
    /// The efforts the model takes (value, title), and the one the turns run at.
    public var efforts: [Item]
    public var effort: String?
    /// A harness check under way, or why the last pick did not take; nil when there is nothing to say.
    public var note: String?
    /// Whether ``note`` reports a failure.
    public var failed: Bool
    /// Whether picks wait (a harness check, the first read).
    public var busy: Bool
    /// What this Mac has signed in, per offered harness (`_acpmux/harness/health`), in ``offered`` order.
    public var accounts: [Account] = []
    /// The startup sign-in check: still reading, or done.
    public var detection: Detection = .resolved
    /// The default the check picked and applied (or what already runs), for Chief's "By default" line.
    public var detected: Detected?
    /// The DEV preview Meet Chief shows instead of this Mac (``HomeChiefOnboardingSimulation/live``: none).
    public var simulation: HomeChiefOnboardingSimulation = .live

    /// One harness's sign-in as the health check reads it, with no secret: what it signs in with and where its
    /// requests go.
    public struct Account: Sendable, Equatable, Identifiable {
        public var id: String
        public var installed: Bool
        /// Signed in (or a sign-in the check cannot see without a Keychain prompt).
        public var ready: Bool
        /// "Claude subscription", "ChatGPT sign-in (~/.codex/auth.json)", "Not signed in".
        public var authSource: String?
        /// "api.anthropic.com", "chatgpt.com", a custom host.
        public var endpoint: String?

        public init(id: String, installed: Bool, ready: Bool, authSource: String?, endpoint: String?) {
            self.id = id
            self.installed = installed
            self.ready = ready
            self.authSource = authSource
            self.endpoint = endpoint
        }
    }

    /// The startup check's progress.
    public enum Detection: Sendable, Equatable {
        case checking
        case resolved
    }

    /// The default Chief runs on after the check.
    public struct Detected: Sendable, Equatable {
        public var harness: String
        public var modelTitle: String
        public var authSource: String?
        public var endpoint: String?
        /// None of Claude, Antigravity or Codex was signed in: Particle-1 stands in.
        public var noneSignedIn: Bool

        public init(harness: String, modelTitle: String, authSource: String?, endpoint: String?, noneSignedIn: Bool) {
            self.harness = harness
            self.modelTitle = modelTitle
            self.authSource = authSource
            self.endpoint = endpoint
            self.noneSignedIn = noneSignedIn
        }
    }

    /// `id`'s account, nil when the check has none.
    public func account(_ id: String?) -> Account? { accounts.first { $0.id == id } }

    /// The model as a sentence names it: Particle-1's own name, else the popup's title ("Opus 5.5"). Only a
    /// "Default (Opus 5.5)" item (a pinned FFI older than the standing rows) is cut to "Opus 5.5", so a model named
    /// "Opus (1M context)" keeps its name (#78331).
    public var shortModelTitle: String {
        if harness == Self.particle { return HomeChiefOnboardingStrings.particle }
        let title = modelTitle
        if model == nil, let open = title.firstIndex(of: "("), title.hasSuffix(")") {
            let inner = title[title.index(after: open)..<title.index(before: title.endIndex)]
            if !inner.isEmpty { return String(inner) }
        }
        return title
    }

    /// The picked effort's title ("High"), nil with none.
    public var effortTitle: String? {
        guard let effort else { return nil }
        return efforts.first { $0.value == effort }?.title ?? effort.capitalized
    }

    public init(harnesses: [Harness], harness: String?, models: [Item], model: String?, modelTitle: String, efforts: [Item],
                effort: String?, modelChosen: Bool = true, note: String? = nil, failed: Bool = false, busy: Bool = false) {
        self.harnesses = harnesses
        self.harness = harness
        self.models = models
        self.model = model
        self.modelChosen = modelChosen
        self.modelTitle = modelTitle
        self.efforts = efforts
        self.effort = effort
        self.note = note
        self.failed = failed
        self.busy = busy
    }
}
