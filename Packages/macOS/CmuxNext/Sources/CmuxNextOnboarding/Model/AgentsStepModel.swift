public import AppKit
public import Observation
import CmuxNextWakeups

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

    /// The vendor's own install page for an agent cmux can install (`acpmux harness install`: Claude Code, Codex,
    /// Antigravity, OpenCode, Pi), shown beside Install for a person who would rather install it by hand; nil for any
    /// other. One cmux can install that acpmux did not find is offered under "More agents" (Leo: "should the thing
    /// show other ones like gemini ? to install/connect"). Gemini CLI has no `acpmux harness install`, so it shows
    /// only once found.
    public var installPage: URL? { Self.installPages[id] }

    public static let installPages: [String: URL] = [
        "claude": "https://docs.anthropic.com/en/docs/claude-code/setup",
        "codex": "https://developers.openai.com/codex/cli",
        "antigravity": "https://antigravity.google",
        "opencode": "https://opencode.ai/docs",
        "pi": "https://github.com/earendil-works/pi",
    ].compactMapValues(URL.init(string:))

    /// The harnesses cmux runs itself (Chief, UniiChat, the Cloud bridge): no coding agent a person sets up, so
    /// onboarding never lists them (Leo, of a "unii" row with UniiChat's sign-in error: "this is weird").
    public static let cmuxHarnessIDs: Set<String> = ["chief", "unii", "cloud-v2"]

    /// The adapters acpmux runs an agent through (its discovery's `codex-acp`, `codex-app-server` and
    /// `opencode-v2`, cmux-tui `config/discover.rs`): a way to run Codex or OpenCode, never an agent of its own,
    /// whether or not the agent's own row is listed. A Mac with only `codex-acp` lists Codex under More agents.
    public static let adapterHarnessIDs: Set<String> = ["codex-acp", "codex-app-server", "opencode-v2"]

    /// The agents the step reads again for while they are missing (``AgentsStepModel/lateDiscovery``).
    public static let leadingAgentIDs = ["claude", "codex"]

    /// Claude Code and Codex first, in that order, then the rest as given: one order for every list of agent rows.
    public static func claudeAndCodexFirst<Row>(_ rows: [Row], id: (Row) -> String) -> [Row] {
        // A local func, not a closure value: it may use the non-escaping `id`.
        func rank(_ row: Row) -> Int { ["claude": 0, "codex": 1][id(row).lowercased()] ?? 2 }
        return rows.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Whether onboarding lists harness `id` as an agent of its own, given every non-terminal harness id
    /// acpmux lists. Not a harness cmux runs itself (``cmuxHarnessIDs``), not an adapter (``adapterHarnessIDs``), and not a second profile of an agent that has its own row: an
    /// id `BASE-…` whose `BASE` is listed (claude-blank is Claude Code; codex-acp and
    /// codex-app-server are Codex; opencode-v2 is OpenCode). A profile is a way to run
    /// the agent, set up in Settings > Agents > Harnesses; signing in to the agent signs it in. One rule
    /// for the card and the immersive Agents stage (a person's `claude-blank.toml` profile, named
    /// "Claude (blank)", showed as a fourth agent).
    public static func listsAsAgent(_ id: String, among ids: Set<String>) -> Bool {
        let id = id.lowercased()
        if cmuxHarnessIDs.contains(id) || adapterHarnessIDs.contains(id) { return false }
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

/// The first-run Agents step: each installed agent CLI with its sign-in and a Sign In that
/// types the agent's login into a terminal tab, and each missing one cmux can install with an
/// Install that runs the vendor's installer and then signs in. Nothing installs unless pressed
/// (Leo, 2026-11-06: offer, never auto-install). Continue and Skip both leave, signed in or not.
@MainActor
@Observable
public final class AgentsStepModel {
    /// An Install the person pressed: running, or what went wrong (shown beside its button).
    public enum Install: Sendable, Equatable {
        case installing
        case failed(String)
    }

    /// The installed agents, each with its sign-in.
    public private(set) var agents: [OnboardingAgent] = []
    /// The agents cmux can install that are not on this Mac (Claude Code, Codex).
    public private(set) var installable: [OnboardingAgent] = []
    /// Each pressed Install by agent id; an agent with none shows its Install at rest.
    public private(set) var installs: [String: Install] = [:]
    /// A read is in flight; the list keeps what it showed.
    public private(set) var loading = false
    /// The first read answered (an empty list then says no agents were found).
    public private(set) var loaded = false
    /// The agent whose Sign In ran last; its terminal tab is where the login runs.
    public private(set) var signingIn: String?
    /// Sign In could not open its terminal tab.
    public private(set) var signInFailed = false
    /// Agents whose login opened in a terminal tab here. Opening it proves nothing: the login may be cancelled.
    public private(set) var loginsOpened: Set<String> = []
    /// Agents whose login opened here and that the person then said are signed in (``confirmLogin(_:)``).
    public private(set) var confirmedLogins: Set<String> = []
    @ObservationIgnored let source: (any AgentSignInSource)?
    @ObservationIgnored private var read: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// The folders agent installers write their command into: Claude Code's own installer (`~/.local/bin`) and
    /// Homebrew's. While an agent waits to be installed they are watched (``InstallFolderWatch``), so an install made
    /// anywhere (the `curl … | bash` the terminal's `claude` hint prints, Settings) turns its Install into Sign In
    /// with no click (first-run findings N5: Chief's card said Install Claude Code until clicked).
    @ObservationIgnored var installFolders = [FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin"),
                                              URL(filePath: "/opt/homebrew/bin"), URL(filePath: "/usr/local/bin")]
    @ObservationIgnored private var installWatch: InstallFolderWatch?
    /// The agents whose install the folders are watched for: the one Chief answers through.
    @ObservationIgnored var watchedInstalls: Set<String> = ["claude"]

    init(source: (any AgentSignInSource)?) {
        self.source = source
    }

    /// When the reads after the first one run while Claude Code or Codex is still missing: acpmux may still be
    /// finding the CLIs (its login-shell PATH read takes up to seconds at a cold start), so a row first read as
    /// missing turns into the installed row by itself, with no click (Leo: "did we still expect to see the
    /// "Install" on claude/codex? ... do we properly detect them later?"). Bounded: about half a minute in all.
    @ObservationIgnored var lateDiscovery = (first: Duration.seconds(2), reads: 4)
    @ObservationIgnored private var lateDiscoveryReads: Task<Void, Never>?

    /// Reads the agents when the step shows, then again (acpmux looking for the CLIs again) while one cmux
    /// installs is missing (``lateDiscovery``: 2, 4, 8 and 16 s after it), only while Claude Code or Codex is.
    func start() {
        guard !loaded, read == nil else { return }
        refresh(recheck: false)
        let late = lateDiscovery
        // task-owner: the step's bounded late-discovery reads; stop() cancels them.
        lateDiscoveryReads = Task { [weak self] in
            var backoff = Backoff(initial: late.first, maximum: late.first * 8, jitter: 0)
            for _ in 0..<late.reads {
                // concurrency-allow: Backoff.wait spaces at most four reads while a CLI acpmux may still find is missing, not a poll period.
                do { try await backoff.wait(owner: "onboarding.agents.late-discovery") } catch { return }
                guard !Task.isCancelled, let self else { return }
                // Only Claude Code and Codex are worth the reads: Antigravity, OpenCode or Pi missing is the usual Mac.
                if self.loaded, !self.installable.contains(where: { OnboardingAgent.leadingAgentIDs.contains($0.id) }) { return }
                if !self.loading, self.installs.isEmpty { self.refresh(recheck: false, reload: true) }
            }
        }
    }

    /// Reads the agents again (`recheck`: acpmux checks each sign-in again; `reload`: acpmux first looks for the CLIs
    /// again, for an install made outside cmux). The newest read wins.
    public func refresh(recheck: Bool, reload: Bool = false) {
        read?.cancel()
        generation += 1
        let mine = generation
        loading = true
        // task-owner: one acpmux read for the shown step; a newer read or stop() cancels it.
        read = Task { [weak self, source] in
            if reload { await source?.reloadAgents() }
            let fresh = await source?.agentSignIns(recheck: recheck) ?? []
            guard let self, !Task.isCancelled, mine == generation else { return }
            show(fresh)
            // Signed in now: the line under the list and the rechecks on coming back stop.
            if fresh.contains(where: { $0.id == signingIn && $0.auth == .signedIn }) { signingIn = nil }
            loading = false
            loaded = true
            read = nil
            finishInstall()
            readFolderChangeSeenDuringRead()
        }
    }

    /// A watched folder changed while a read was in flight; read again once it lands.
    @ObservationIgnored private var folderChangedDuringRead = false

    private func readFolderChangeSeenDuringRead() {
        guard folderChangedDuringRead else { return }
        folderChangedDuringRead = false
        // The read just shown found the agent (the watch ended with it): nothing is waiting to be installed.
        if installWatch != nil { installFolderChanged() }
    }

    /// The install whose read has not landed yet: the next read that lands (the install's own, or one
    /// that superseded it, such as another card's focus refresh) ends it with the agent's Sign In.
    @ObservationIgnored private var installAwaitingRead: String?

    /// Ends ``installAwaitingRead`` from the read just shown: its Sign In runs when the agent is found,
    /// else the failure stays beside its button.
    private func finishInstall() {
        guard let id = installAwaitingRead else { return }
        installAwaitingRead = nil
        // The installer finished but acpmux does not find the agent yet: say so beside the button.
        guard agents.contains(where: { $0.id == id }) else {
            return installs[id] = .failed("installed, but cmux does not find it yet; reopen cmux to look again")
        }
        installs[id] = nil
        signIn(id)
    }

    private func show(_ fresh: [OnboardingAgent]) {
        agents = fresh.filter(\.installed)
        installable = fresh.filter { !$0.installed && $0.installPage != nil }
        // Only while an agent the watch is for is missing: a Codex nobody installs must not keep a watch (and a
        // full sign-in recheck on every `brew upgrade` write) for the whole launch.
        if !installable.contains(where: { watchedInstalls.contains($0.id) }) {
            installWatch = nil
        } else if installWatch == nil {
            installWatch = InstallFolderWatch(folders: installFolders) { [weak self] in self?.installFolderChanged() }
        }
    }

    /// A watched folder changed: acpmux looks for the CLIs again, then the agents are read. One read at a time: a
    /// change during a read is read once after it (a burst of writes, such as an installer's or Homebrew's, is one
    /// more read, not one per entry, and not none).
    func installFolderChanged() {
        guard !loading else { return folderChangedDuringRead = true }
        refresh(recheck: true, reload: true)
    }


    /// The window became key again: after a Sign In, acpmux checks the sign-ins again.
    public func cameBack() {
        guard signingIn != nil else { return }
        refresh(recheck: true)
    }

    /// Sign In: the agent's login in a terminal tab, where the person answers it.
    public func signIn(_ id: String) {
        guard let agent = agents.first(where: { $0.id == id }), agent.offersSignIn else { return }
        signingIn = id
        signInFailed = false
        // task-owner: one sign-in the person asked for; it only opens the terminal tab.
        Task { [weak self, source] in
            let opened = await source?.signInAgent(id) ?? false
            guard let self else { return }
            if opened { loginsOpened.insert(id) }
            guard signingIn == id else { return }
            signInFailed = !opened
        }
    }

    /// Signed in, or unknown with its login confirmed by the person (``confirmedLogins``). Claude Code's Keychain
    /// login reads as unknown until a session proves it, so the person's word is the only completion it has.
    public func countsAsSignedIn(_ agent: OnboardingAgent) -> Bool {
        agent.auth == .signedIn || agent.auth == .unknown && confirmedLogins.contains(agent.id)
    }

    /// A login opened here whose sign-in reads as unknown, not yet confirmed: the person finishes it in its
    /// terminal tab and says so, or signs in again.
    public func awaitsConfirmation(_ agent: OnboardingAgent) -> Bool {
        agent.auth == .unknown && loginsOpened.contains(agent.id) && !confirmedLogins.contains(agent.id)
    }

    /// The person says the login that opened here finished. Only for an agent whose login opened here and whose
    /// sign-in reads as unknown; a known signed-out agent stays signed out.
    public func confirmLogin(_ id: String) {
        guard let agent = agents.first(where: { $0.id == id }), awaitsConfirmation(agent) else { return }
        confirmedLogins.insert(id)
    }

    /// Install: the agent's vendor installer, then its row reads again and its Sign In runs,
    /// so the person goes straight from Install to the login. A failure stays beside the button.
    public func install(_ id: String) {
        // One install at a time: a second could finish first and its read would skip this one's sign-in.
        guard installable.contains(where: { $0.id == id }), !installs.values.contains(.installing) else { return }
        installs[id] = .installing
        // task-owner: one install the person asked for; it ends with the installer (acpmux bounds it).
        Task { [weak self, source] in
            let failure: String? = if let source { await source.installAgent(id) } else { "cmux could not reach its agents service" }
            guard let self else { return }
            if let failure {
                installs[id] = .failed(failure)
                return
            }
            // The read after the install wins over any read in flight from before it. A newer read (another
            // card's focus refresh) may supersede this one; whichever lands first ends the install.
            installAwaitingRead = id
            read?.cancel()
            read = nil
            generation += 1
            let mine = generation
            let fresh = await source?.agentSignIns(recheck: true) ?? []
            guard mine == generation else { return }
            show(fresh)
            loading = false
            loaded = true
            finishInstall()
            readFolderChangeSeenDuringRead()
        }
    }

    func stop() {
        read?.cancel()
        read = nil
        lateDiscoveryReads?.cancel()
        lateDiscoveryReads = nil
        installWatch = nil
        folderChangedDuringRead = false
        loading = false
    }
}
