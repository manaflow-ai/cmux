import CmuxNextHomeModel

/// Chief's engine as its brain reports it (`chief.engine.get`): the harnesses offered, each one's models, and the
/// model and effort the turns run on now. A value, so Meet Chief holds no engine source; the Home engine fills it
/// (``HomeNativeTranscriptView/showChiefOnboarding(_:)``).
public struct HomeChiefOnboardingEngine: Sendable, Equatable {
    /// One harness: its acpmux id, its name, and whether it is the one a Chief runs on by default.
    public struct Harness: Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var isDefault: Bool

        public init(id: String, title: String, isDefault: Bool) {
            self.id = id
            self.title = title
            self.isDefault = isDefault
        }
    }

    /// One row of a model or effort list: Default (nil value) or a value with its title.
    public struct Item: Sendable, Equatable, Identifiable {
        public var value: String?
        public var title: String
        public var isHeader: Bool

        public init(value: String?, title: String, isHeader: Bool = false) {
            self.value = value
            self.title = title
            self.isHeader = isHeader
        }

        public var id: String { value ?? "default" }
    }

    /// One harness's models, for a list that shows every harness at once.
    public struct Group: Sendable, Equatable, Identifiable {
        /// The harness's acpmux id.
        public var id: String
        public var title: String
        public var models: [Item]

        public init(id: String, title: String, models: [Item]) {
            self.id = id
            self.title = title
            self.models = models
        }
    }

    /// Antigravity's acpmux harness id (acpmux `discover`: `agy` on PATH).
    public static let antigravity = "antigravity"
    /// Particle-1's: acpmux's built-in cmux models harness (`CMUX_MODELS_PROFILE`), which starts on Particle-1.
    public static let particle = "cmux"

    /// The harnesses offered, in the order the startup check prefers them: Claude (the default), Antigravity,
    /// Codex, then Particle-1 (free). A harness this Mac lacks still shows, with how to connect it.
    public static var offered: [Harness] {
        [
            Harness(id: ChiefBackend.claude.id, title: HomeChiefOnboardingStrings.harnessName(ChiefBackend.claude.id), isDefault: true),
            Harness(id: antigravity, title: HomeChiefOnboardingStrings.harnessName(antigravity), isDefault: false),
            Harness(id: ChiefBackend.codex.id, title: HomeChiefOnboardingStrings.harnessName(ChiefBackend.codex.id), isDefault: false),
            Harness(id: particle, title: HomeChiefOnboardingStrings.harnessName(particle), isDefault: false),
        ]
    }

    /// The offered harness that `running` runs on: its own, Claude's for a Claude route (`claude-cr`), nil for none
    /// of them.
    public static func card(for running: String) -> String? {
        if offered.contains(where: { $0.id == running }) { return running }
        return running.hasPrefix(ChiefBackend.claude.id) ? ChiefBackend.claude.id : nil
    }

    public var harnesses: [Harness]
    /// The harness the turns run on (one of ``harnesses``' ids), nil while it is none of them.
    public var harness: String?
    /// The running harness's models, Default first.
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
    /// Every offered harness's models (the running one's are ``models``).
    public var groups: [Group]
    /// A harness check under way, or why the last pick did not take; nil when there is nothing to say.
    public var note: String?
    /// Whether ``note`` reports a failure.
    public var failed: Bool
    /// Whether picks wait (the first read).
    public var busy: Bool

    public init(harnesses: [Harness], harness: String?, models: [Item], model: String?, modelTitle: String, efforts: [Item],
                effort: String?, groups: [Group] = [], modelChosen: Bool = true, note: String? = nil, failed: Bool = false,
                busy: Bool = false) {
        self.harnesses = harnesses
        self.harness = harness
        self.models = models
        self.model = model
        self.modelChosen = modelChosen
        self.modelTitle = modelTitle
        self.efforts = efforts
        self.effort = effort
        self.groups = groups
        self.note = note
        self.failed = failed
        self.busy = busy
    }

    /// The model the person chose; nil while the Chief follows the harness's default (``model`` then names the
    /// row that stands for it).
    public var chosenModel: String? { modelChosen ? model : nil }

    /// The model as a short label names it: the list's title ("Opus 5.5"). Only a "Default (Opus 5.5)" item (a
    /// pinned FFI older than the standing rows) is cut to "Opus 5.5", so "Opus (1M context)" keeps its name.
    public var shortModelTitle: String {
        let title = modelTitle
        if model == nil, let open = title.firstIndex(of: "("), title.hasSuffix(")") {
            let inner = title[title.index(after: open)..<title.index(before: title.endIndex)]
            if !inner.isEmpty { return String(inner) }
        }
        return title
    }

    /// The running effort's title, nil when the model takes none.
    public var effortTitle: String? {
        guard let effort else { return nil }
        return efforts.first { $0.value == effort }?.title
    }
}
