public import Foundation; public import CmuxNextPageContract
public import Observation

/// Whether Home shows the Set Up cmux card (goal next-first-run-setup; Lawrence 2026-10-09: "i do not want new
/// window ... just drop user into main screen asap"). A first run starts it in place of the first-run windows:
/// the Agents window and the CLI toast at launch mark themselves shown, so their rows on the card are the one
/// place they are offered. The launch's classic import never asks: it brings every classic workspace over, and the
/// card's cmux Classic row says what it brought (``classicMigration(seam:offer:imported:_:)``). Hide or every row done ends first-run setup, per channel (`defaults`), and marks this Mac's first
/// launch finished (``OnboardingWindowPresenter/historyShownKey``). An explicit reopen keeps the card visible until Hide.
@MainActor
@Observable
public final class FirstRunSetup {
    /// UserDefaults: "pending" for first run, "reopened" for an explicit visit, "ended" once hidden or done.
    public static let stateKey = "home.firstRun.setupCard"
    /// Whether Home shows the card now.
    public private(set) var shows: Bool
    @ObservationIgnored private let defaults: UserDefaults

    /// `skipsOnboarding` (`--skip-onboarding`, `CMUX_NEXT_SKIP_ONBOARDING=1`): the card stays away for this launch
    /// and starts on none, and a card still pending returns on the next launch that does not skip.
    public init(defaults: UserDefaults = .standard, skipsOnboarding: Bool = false) {
        self.defaults = defaults
        self.skipsOnboarding = skipsOnboarding
        shows = !skipsOnboarding && ["pending", "reopened"].contains(defaults.string(forKey: Self.stateKey) ?? "")
        hiddenChiefNeed = defaults.string(forKey: Self.chiefAgentHiddenKey).flatMap(ChiefAgentCard.Need.init(rawValue:))
    }

    @ObservationIgnored private let skipsOnboarding: Bool
    /// Observed (not ignored): ``needsChiefAgent`` reads it, so a model made after a reader subscribed wakes it.
    private var agentsModel: AgentsStepModel?

    /// The agent Chief answers through when no route is configured: the person's own Claude Code.
    public static let chiefAgentID = ChiefAgentCard.agentID
    /// UserDefaults: the ``ChiefAgentCard/Need`` the person hid the Chief card in; it stays away, across launches,
    /// while Claude Code lacks the same thing (cmux#84215: Hide used to last until the next launch only).
    public static let chiefAgentHiddenKey = "home.firstRun.chiefAgentCardHidden"

    /// Hide on the Chief card: the state it was hidden in (``chiefAgentHiddenKey``).
    private var hiddenChiefNeed: ChiefAgentCard.Need?

    /// What the person's own Claude Code lacks, by acpmux's read alone, whatever engine a Chief runs on: acpmux
    /// answered and Claude Code is not installed, or its sign-in check says signed out or expired, or its login
    /// opened here waits to be confirmed. A read not made yet, a list acpmux did not answer (Claude Code not
    /// listed at all) and an unknown sign-in (a Keychain login) are no evidence: nil.
    var chiefAgentLack: ChiefAgentCard.Need? {
        guard let model = agentsModel, model.loaded else { return nil }
        if model.installable.contains(where: { $0.id == Self.chiefAgentID }) { return .install }
        guard let agent = model.agents.first(where: { $0.id == Self.chiefAgentID }) else { return nil }
        if agent.auth == .signedOut || agent.auth == .expired { return .signIn }
        return model.awaitsConfirmation(agent) ? .confirm : nil
    }

    /// Whether Home's Chief chat shows the card's Chief form (first-run findings rows 1 and 4: with onboarding off,
    /// a fresh Mac opened straight into Home and Chief refused every message): only for a Chief that answers
    /// through the person's own Claude Code (`harness`: its engine, nil for the brain's default; `cloud`: a Cloud
    /// Chief, never), on evidence that Claude Code cannot answer (``chiefAgentLack``), unless a configured Claude
    /// route answers or the person hid it in this state (``ChiefAgentCard/shown(need:usesRoute:harness:cloud:hidden:)``).
    /// Independent of the onboarding switch.
    public func needsChiefAgent(harness: String?, cloud: Bool = false) -> Bool {
        ChiefAgentCard.shown(need: chiefAgentLack, usesRoute: agentsModel?.source?.chiefUsesRoute == true, harness: harness,
                             cloud: cloud, hidden: hiddenChiefNeed) != nil
    }

    /// ``needsChiefAgent(harness:cloud:)`` for a Chief on the brain's default engine (Claude Code).
    public var needsChiefAgent: Bool { needsChiefAgent(harness: nil) }

    /// Which Set Up card Chief's chat shows (``SetupCardHost``).
    public enum CardForm: Sendable, Equatable {
        /// The whole Set Up cmux card, while ``FirstRunSetup/shows``.
        case full
        /// Only the agent Chief answers through, while ``FirstRunSetup/needsChiefAgent``.
        case chief
    }

    /// The card a Chief's chat shows now, or `nil` for none: the whole card while ``shows``, else its Chief form while
    /// ``needsChiefAgent(harness:cloud:)`` for that Chief's engine (`chiefHarness`) and place (`cloud`).
    public func cardForm(chiefHarness: String?, cloud: Bool) -> CardForm? {
        shows ? .full : needsChiefAgent(harness: chiefHarness, cloud: cloud) ? .chief : nil
    }

    /// Reads the agents once (the shared model's first read), so ``needsChiefAgent`` can answer.
    public func checkChiefAgent(source: (any AgentSignInSource)?) {
        agents(source: source).start()
    }

    /// Hide on the Chief card: away, across launches, while Claude Code lacks what it lacks now; Chief's own reply
    /// still says what is missing.
    public func hideChiefAgent() {
        guard let need = chiefAgentLack else { return }
        hiddenChiefNeed = need
        defaults.set(need.rawValue, forKey: Self.chiefAgentHiddenKey)
    }

    /// The card's agent installs and sign-ins, one for every card this launch: a card made again (another Home
    /// conversation, a new window) shows an install already running, starts no second one, and the install's
    /// sign-in still runs when it ends. `source` serves the first card's call.
    public func agents(source: (any AgentSignInSource)?) -> AgentsStepModel {
        if let agentsModel { return agentsModel }
        let model = AgentsStepModel(source: source)
        agentsModel = model
        return model
    }

    /// At launch, after the classic migration: a first run starts the card and marks the windows it replaces
    /// (`replacedKeys`: their once flags) shown. True when the card started now. Never twice, and never on an
    /// upgrade (`isFirstRun` false) or when the first-run Agents window already showed on this channel. With
    /// VoiceOver on (`screenReader`) the windows show as before: VoiceOver can press the Agents window's
    /// Chromium page, not the card's WebKit one (manaflow-ai/cmux#37809).
    @discardableResult
    public func begin(isFirstRun: Bool, replacedKeys: [String], screenReader: Bool = false) -> Bool {
        guard isFirstRun, !screenReader, !skipsOnboarding, defaults.string(forKey: Self.stateKey) == nil,
              !defaults.bool(forKey: OnboardingWindowPresenter.agentsShownKey) else { return false }
        for key in [OnboardingWindowPresenter.agentsShownKey] + replacedKeys { defaults.set(true, forKey: key) }
        defaults.set("pending", forKey: Self.stateKey)
        shows = true
        return true
    }

    /// What a launch's first-run steps do: start the card now, leave them to a card that started on an earlier
    /// launch (pending or ended: the old windows never run after it),
    /// or run the first-run windows (no card ever started).
    public enum Route: Equatable, Sendable { case startCard, cardOwns, windows }

    /// The launch's first-run route; starts the card when ``begin(isFirstRun:replacedKeys:screenReader:)`` does. Decided
    /// before the launch's classic migration: a card that shows waits for it (``awaitsClassic``) from here, before any
    /// card is drawn, until ``classicMigration(seam:offer:imported:_:)`` ends or ``classicSettled()`` says it does not run.
    public func route(isFirstRun: Bool, replacedKeys: [String], screenReader: Bool = false) -> Route {
        let route: Route = begin(isFirstRun: isFirstRun, replacedKeys: replacedKeys, screenReader: screenReader) ? .startCard
            : defaults.string(forKey: Self.stateKey) == nil ? .windows : .cardOwns
        if shows { awaitsClassic = true }
        return route
    }

    /// The launch's classic migration does not run (not a shipping build): the card waits for it no longer.
    public func classicSettled() {
        awaitsClassic = false
    }

    /// What the launch's classic import would bring, shown on the card's cmux Classic row while it comes over.
    public struct ClassicOffer: Equatable, Sendable {
        public var workspaces: Int
        /// The classic app that saved it, as its Dock names it (`ClassicImportPreviewStrings.appName`).
        public var app: String
        /// When it saved (seconds since 1970), and whether that app is still open (its autosave, not its quit save).
        public var savedAt: Double
        public var running: Bool
        /// Import loads these pages, reconnects these hosts and resumes these chats, so the row says so first.
        public var browserTabs: Int
        public var sshWorkspaces: Int
        public var agentChats: Int

        public init(workspaces: Int, app: String, savedAt: Double, running: Bool, browserTabs: Int = 0, sshWorkspaces: Int = 0, agentChats: Int = 0) {
            (self.workspaces, self.app, self.savedAt, self.running) = (workspaces, app, savedAt, running)
            (self.browserTabs, self.sshWorkspaces, self.agentChats) = (browserTabs, sshWorkspaces, agentChats)
        }

        /// Import does more than make workspaces: it loads pages, connects to hosts or resumes chats.
        public var resumes: Bool { browserTabs + sshWorkspaces + agentChats > 0 }
    }

    /// The cmux Classic row's offer once the launch's import started bringing it over.
    public private(set) var classic: ClassicOffer?
    /// The row's answer: always accepted once the launch's import starts (it never asks), nil before.
    public private(set) var classicAnswer: ClassicImportAnswer?
    /// After the import started: nil while the migration still runs, true once it brought the workspaces, false when it failed.
    /// The row says Imported only from this.
    public private(set) var classicImported: Bool?
    /// The launch's classic migration has not decided yet whether it brings anything: the card does not end before it
    /// has, so a migration that reads slowly cannot lose its row (as an agent row waits for acpmux's read).
    public private(set) var awaitsClassic = false

    /// Runs the launch's classic migration (`run`, given its confirmation). The launch never asks: every classic
    /// workspace comes over by default (Aziz, 2026-12-16: "cmux next must migrate all workspaces from cmux classic by
    /// default. dont ask the user."). The confirmation `run` gets accepts at once and, while the card shows, puts
    /// `offer` of the daemon's preview on its cmux Classic row, which reads Importing then Imported. `seam` (a test's
    /// answer) wins. `imported` says whether the import made anything (an import whose every workspace failed returns
    /// without throwing): the row says Imported only then.
    public func classicMigration<Preview, T>(seam: (@MainActor (Preview) async -> ClassicImportAnswer)?,
                                    offer: @escaping @MainActor (Preview) -> ClassicOffer?,
                                    imported: (T) -> Bool = { _ in true },
                                    _ run: (@escaping @MainActor (Preview) async -> ClassicImportAnswer) async throws -> T) async rethrows -> T {
        defer { awaitsClassic = false }
        if let seam { return try await run(seam) }
        if shows { awaitsClassic = true }
        do {
            let result = try await run { [weak self] plan in
                self?.startClassic(offer(plan))
                return .accepted
            }
            if classicAnswer == .accepted { classicImported = imported(result) }
            return result
        } catch {
            if classicAnswer == .accepted { classicImported = false }
            throw error
        }
    }

    /// The launch's import starts: the row shows what it brings, as Importing (no card: nothing to show).
    private func startClassic(_ offer: ClassicOffer?) {
        guard shows, let offer else { return }
        (classic, classicAnswer, classicImported) = (offer, .accepted, nil)
    }

    /// Hide, or first-run completion: the card leaves until explicitly reopened, and this Mac's first launch is finished.
    public func end() {
        guard defaults.string(forKey: Self.stateKey) != "ended" else { return }
        defaults.set(true, forKey: OnboardingWindowPresenter.historyShownKey)
        defaults.set("ended", forKey: Self.stateKey)
        shows = false
    }

    /// Shows the card again from a release action, preserving rows that were already answered.
    /// This explicit request works even when automatic onboarding is skipped. It never changes first-run
    /// markers or reopens the first-run windows, and refreshes the shared agent model without restarting installs.
    public func reopen() {
        defaults.set("reopened", forKey: Self.stateKey)
        agentsModel?.refresh(recheck: true)
        shows = true
    }

    /// Automatically dismisses first-run setup; a requested visit stays so completed rows can be reviewed.
    func complete() {
        guard defaults.string(forKey: Self.stateKey) != "reopened" else { return }
        end()
    }
}
