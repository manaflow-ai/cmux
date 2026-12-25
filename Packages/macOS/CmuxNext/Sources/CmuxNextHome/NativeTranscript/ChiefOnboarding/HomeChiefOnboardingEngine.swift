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

    /// A harness's setup on this Mac, as acpmux's `_acpmux/account/readiness` reports it (the model picker's rule:
    /// signed in only with a sign-in acpmux can see), with the ways it signs in, best first.
    public struct Setup: Sendable, Equatable {
        public enum State: String, Sendable { case notInstalled, signInRequired, ready }
        public var state: State
        /// The signed-in account's email or login, when ready.
        public var label: String?
        /// `browser`, `device` or `key`, in acpmux's order.
        public var ways: [String]

        public init(state: State, label: String? = nil, ways: [String] = []) {
            self.state = state
            self.label = label
            self.ways = ways
        }
    }

    /// The setup under way on the harness step, or how the last one failed.
    public enum Activity: Sendable, Equatable {
        case installing(String)
        /// A sign-in waits for the browser; `code` is a device code to type there.
        case signingIn(String, code: String?)
        case failed(String, message: String)
        /// Its sign-in page shows a code to paste here; `failed`, the last one pasted was wrong.
        case enteringCode(String, failed: Bool)

        public var harness: String {
            switch self {
            case .installing(let id), .signingIn(let id, _), .failed(let id, _), .enteringCode(let id, _): id
            }
        }
    }

    /// Antigravity's acpmux harness id (acpmux `discover`: `agy` on PATH).
    public static let antigravity = "antigravity"
    /// OpenCode's acpmux harness id (acpmux `discover`: `opencode acp`, signed in with an OpenCode key).
    public static let opencode = "opencode"

    /// The harness cards the step offers, in the lab's order (outputs/2026-12-09-chief-onboarding-harnesses): Claude
    /// (the default), Codex, Antigravity and OpenCode. A harness this Mac lacks still shows; picking it reports why it
    /// did not take.
    public static var offered: [Harness] {
        [
            Harness(id: ChiefBackend.claude.id, title: ChiefBackend.claude.title, isDefault: true),
            Harness(id: ChiefBackend.codex.id, title: ChiefBackend.codex.title, isDefault: false),
            Harness(id: antigravity, title: HomeChiefOnboardingStrings.antigravity, isDefault: false),
            Harness(id: opencode, title: HomeChiefOnboardingStrings.opencode, isDefault: false),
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
    /// Each offered harness's setup on this Mac, by id; empty (or a harness missing) while acpmux has not said, as
    /// from an older acpmux: then nothing waits on a sign-in, as before.
    public var setups: [String: Setup] = [:]
    /// The install or sign-in under way, or the last one's failure.
    public var activity: Activity?
    /// The sign-in way the person picked, by harness (else its first).
    public var ways: [String: String] = [:]

    /// Whether `id` may run Chief's turns now: signed in, or acpmux has not said.
    public func isReady(_ id: String?) -> Bool {
        guard let id, let setup = setups[id] else { return true }
        return setup.state == .ready
    }

    /// The way `id` signs in now: the picked one, else its first.
    public func way(for id: String) -> String? {
        let ways = setups[id]?.ways ?? []
        return self.ways[id].flatMap { ways.contains($0) ? $0 : nil } ?? ways.first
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
