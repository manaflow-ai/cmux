public import AppKit
public import Foundation

/// One agent CLI on this Mac and whether it is signed in, as acpmux reports it.
public struct OnboardingAgent: Sendable, Equatable {
    public enum Auth: String, Sendable {
        case signedIn, signedOut, expired, unknown
    }

    public let id: String
    public let name: String
    /// The agent's mark id (the App draws it); nil for the generic glyph.
    public let brand: String?
    public let auth: Auth
    /// Its CLI is on this Mac. A missing one is listed only when cmux can install it
    /// (``installPage`` is set), with an Install instead of a Sign In.
    public let installed: Bool
    /// Why acpmux could not check or start it (a `--version` probe that failed, a launcher error), shown as
    /// its status; nil when nothing is wrong. An installed agent with a problem is still listed, never hidden.
    public let problem: String?

    public init(id: String, name: String, brand: String?, auth: Auth, installed: Bool = true, problem: String? = nil) {
        self.id = id
        self.name = name
        self.brand = brand
        self.auth = auth
        self.installed = installed
        self.problem = problem
    }

    /// Sign In shows for every installed agent not known to be signed in (Claude Code reports unknown), and for
    /// one with a problem, whose sign-in the failed check cannot vouch for.
    public var offersSignIn: Bool { installed && (auth != .signedIn || problem != nil) }

    /// The vendor's own install page for an agent cmux can install (`acpmux harness install`: Claude Code, Codex),
    /// shown beside Install for a person who would rather install it by hand; nil for any other.
    public var installPage: URL? { Self.installPages[id] }

    public static let installPages: [String: URL] = [
        "claude": "https://docs.anthropic.com/en/docs/claude-code/setup",
        "codex": "https://developers.openai.com/codex/cli",
    ].compactMapValues(URL.init(string:))

    /// The harnesses cmux runs itself (Chief, UniiChat, the Cloud bridge): no coding agent a person sets up, so
    /// onboarding never lists them (Leo, of a "unii" row with UniiChat's sign-in error: "this is weird").
    public static let cmuxHarnessIDs: Set<String> = ["chief", "unii", "cloud-v2"]

    /// Claude Code and Codex first, in that order, then the rest as given: one order for every list of agent rows.
    public static func claudeAndCodexFirst<Row>(_ rows: [Row], id: (Row) -> String) -> [Row] {
        func rank(_ row: Row) -> Int {
            ["claude": 0, "codex": 1][id(row).lowercased()] ?? 2
        }
        return rows.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Whether onboarding lists harness `id` as an agent of its own, given every non-terminal harness id
    /// acpmux lists. Not a harness cmux runs itself (``cmuxHarnessIDs``), and not a second profile of an agent that has its own row: an
    /// id `BASE-…` whose `BASE` is listed (claude-blank is Claude Code; codex-acp and
    /// codex-app-server are Codex; opencode-v2 is OpenCode). A profile is a way to run
    /// the agent, set up in Settings > Agents > Harnesses; signing in to the agent signs it in. One rule
    /// for the card and the immersive Agents stage (a person's `claude-blank.toml` profile, named
    /// "Claude (blank)", showed as a fourth agent).
    public static func listsAsAgent(_ id: String, among ids: Set<String>) -> Bool {
        let id = id.lowercased()
        if cmuxHarnessIDs.contains(id) { return false }
        guard let dash = id.firstIndex(of: "-") else { return true }
        return !ids.contains(String(id[..<dash]))
    }
}

/// The installed agent CLIs and their sign-ins (the App's acpmux harnesses): what the Agents
/// step lists and what its Sign In runs. No credential is read through it; acpmux reports the state.
@MainActor
public protocol AgentSignInSource: AnyObject {
    /// The agent CLIs installed on this Mac with their sign-in (`recheck`: acpmux checks
    /// again). Empty when acpmux is not here or did not answer.
    func agentSignIns(recheck: Bool) async -> [OnboardingAgent]
    /// acpmux looks for the agent CLIs again (its profiles and PATH): an install made outside cmux, such as the
    /// `curl … | bash` the terminal's `claude` hint prints, is listed only after this (first-run findings N5).
    func reloadAgents() async
    /// Types `id`'s login into a new terminal tab; false when no tab could open.
    func signInAgent(_ id: String) async -> Bool
    /// Installs `id`'s CLI through its vendor's official installer (`acpmux harness install`),
    /// only because the person pressed Install. Nil when it installed, else what went wrong.
    func installAgent(_ id: String) async -> String?
    /// The agent's mark at `side` points, nil for the generic glyph.
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage?
    /// Chief answers through a configured Claude route (CodeRouter, subrouter) rather than the person's own
    /// Claude Code, so a missing or signed-out Claude Code does not stop it (optchat-chief `default_harness`).
    var chiefUsesRoute: Bool { get }
    /// The Agents step's in-place sign-in (``OnboardingSignIn``); nil keeps the step as before.
    var onboardingSignIn: OnboardingSignIn? { get }
}

extension AgentSignInSource {
    /// Nothing to reload by default: a source that reads the CLIs itself sees an install at once.
    public func reloadAgents() async {}
    /// No route by default: Chief answers through the person's own Claude Code.
    public var chiefUsesRoute: Bool { false }
    /// No in-place sign-in by default.
    public var onboardingSignIn: OnboardingSignIn? { nil }
}
