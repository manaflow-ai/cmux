public import CmuxNextHomeModel

/// What Meet Chief shows (``HomeNativeTranscriptView/showChiefOnboarding(_:)``, as rows of the chat: ``HomeChiefOnboardingRows``): a value copy of
/// ``ChiefOnboarding`` with the Chief's engine and what the startup check found, so the view holds no reference to
/// the model (the Home's snapshot boundary).
public struct HomeChiefOnboardingState: Sendable, Equatable {
    /// The rules' step (one step: the whole of Meet Chief is one conversation).
    public var step: ChiefOnboardingStep
    /// The step's place, from 0.
    public var index: Int
    /// How many steps there are.
    public var count: Int
    /// The permission mode of Chief's own turns.
    public var mode: ChiefPermissionMode
    /// Whether the person may change the mode here.
    public var canChooseMode: Bool
    /// An administrator sets the mode.
    public var modeManaged: Bool
    /// Whether Chief routes each subagent to the best agent (`chief.autoRouteSubagents`).
    public var autoRoute: Bool
    /// The last change did not save.
    public var writeFailed: Bool
    /// Chief's engine; nil until the brain answers, or with no engine to show.
    public var engine: HomeChiefOnboardingEngine?
    /// What the startup check found.
    public var setup = HomeChiefOnboardingSetup.checking
    /// The message the person sent while the check ran: it shows as sent, and goes once the check answers.
    public var held: String?
    /// The last rename did not take.
    public var renameFailed = false
    /// The Chief's name now.
    public var chiefName = ""

    public init(step: ChiefOnboardingStep, index: Int, count: Int, mode: ChiefPermissionMode, canChooseMode: Bool,
                modeManaged: Bool, autoRoute: Bool, writeFailed: Bool, engine: HomeChiefOnboardingEngine? = nil) {
        self.step = step
        self.index = index
        self.count = count
        self.mode = mode
        self.canChooseMode = canChooseMode
        self.modeManaged = modeManaged
        self.autoRoute = autoRoute
        self.writeFailed = writeFailed
        self.engine = engine
    }

    /// The state for `onboarding` now; nil while it does not show. Read inside observation, it follows every
    /// change the view draws (a pick, a setting changed elsewhere).
    /// - Parameter onboarding: The app's Meet Chief.
    @MainActor
    public init?(_ onboarding: ChiefOnboarding) {
        guard onboarding.shows else { return nil }
        self.init(step: onboarding.step, index: onboarding.index, count: onboarding.steps.count, mode: onboarding.mode,
                  canChooseMode: onboarding.canChooseMode, modeManaged: onboarding.modeManaged, autoRoute: onboarding.autoRoute,
                  writeFailed: onboarding.writeFailed)
    }

    /// Whether Back shows (never: there is one step).
    public var canGoBack: Bool { index > 0 }
    /// Whether `next` ends it (always: there is one step).
    public var isLast: Bool { index >= count - 1 }

    // MARK: What Chief says

    /// The harness the turns run on: the engine's, else the check's default.
    public var harness: String? { engine?.harness ?? setup.winner }

    /// What the check found for the running harness.
    public var connection: HomeChiefOnboardingSetup.Connection? { setup.connection(harness) }

    /// The running model as Chief names it: the check's own name while its default still runs, else the engine's.
    public var modelName: String {
        if let name = setup.winnerModel, harness == setup.winner, engine?.chosenModel == nil || engine?.chosenModel == setup.winnerModelID { return name }
        if let engine, !engine.shortModelTitle.isEmpty { return engine.shortModelTitle }
        return setup.winnerModel ?? HomeChiefOnboardingStrings.defaultModel
    }

    /// "Claude subscription · api.anthropic.com": where the running harness's credential comes from and where its
    /// turns go; nil when the check knows neither.
    public var receipt: String? { Self.receipt(connection) }

    static func receipt(_ connection: HomeChiefOnboardingSetup.Connection?) -> String? {
        let parts = [connection?.account, connection?.endpoint].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A Mac where nothing can run a turn yet: none of Claude, Antigravity and Codex is signed in, and the person
    /// has not picked Particle-1. Chief offers Particle-1 and the sign-ins in place of the model pill.
    public var needsConnection: Bool {
        setup.phase == .clean && harness != HomeChiefOnboardingEngine.particle && connection?.isReady != true
    }

    /// Chief's line about what it runs on: nil while the check runs. The default while the person changed nothing;
    /// what runs now after a pick; on a clean Mac, the offer of Particle-1.
    public var engineLine: String? {
        if setup.phase == .checking || setup.phase == .failed { return nil }
        if needsConnection { return HomeChiefOnboardingStrings.cleanLine }
        guard let harness else { return nil }
        if harness == HomeChiefOnboardingEngine.particle { return HomeChiefOnboardingStrings.particleLine(receipt: receipt) }
        let name = HomeChiefOnboardingStrings.harnessName(harness)
        // "By default" only while the check's own pick runs: the same harness with another model is a change.
        let isDefault = harness == setup.winner && (engine?.chosenModel == nil || setup.winnerModelID == nil || engine?.chosenModel == setup.winnerModelID)
        return isDefault
            ? HomeChiefOnboardingStrings.defaultLine(model: modelName, harness: name, receipt: receipt)
            : HomeChiefOnboardingStrings.changedLine(model: modelName, harness: name, receipt: receipt)
    }

    /// Chief's words, in order, as the chat keeps them once the person sends a first message: who Chief is, what it
    /// does, and what it runs on.
    public var greeting: [String] {
        [HomeChiefOnboardingStrings.hello, HomeChiefOnboardingStrings.about] + [engineLine].compactMap { $0 }
    }
}
