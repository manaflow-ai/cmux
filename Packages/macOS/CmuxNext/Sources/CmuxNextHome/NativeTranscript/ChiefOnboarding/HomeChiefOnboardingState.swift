public import CmuxNextCompat
public import CmuxNextHomeModel

/// What Meet Chief's card shows (``HomeNativeTranscriptView/showChiefOnboarding(_:)``): a value copy of
/// ``ChiefOnboarding``, so the card holds no reference to the model (the Home's snapshot boundary).
public struct HomeChiefOnboardingState: Sendable, Equatable {
    /// The step on screen.
    public var step: ChiefOnboardingStep
    /// The step's place, from 0.
    public var index: Int
    /// How many steps there are.
    public var count: Int
    /// The mode the customize step shows.
    public var mode: ChiefPermissionMode
    /// Whether the person may change the mode here.
    public var canChooseMode: Bool
    /// An administrator sets the mode (the customize step says so instead of offering the choice).
    public var modeManaged: Bool
    /// Whether Chief routes each subagent to the best agent (`chief.autoRouteSubagents`).
    public var autoRoute: Bool
    /// The last change did not save.
    public var writeFailed: Bool
    /// The harness step's engine; nil until the brain answers, or with no engine to show.
    public var engine: HomeChiefOnboardingEngine?
    /// The last rename did not take.
    public var renameFailed = false
    /// The Chief's name now (the customize step's field and monogram).
    public var chiefName = ""
    /// Localized display titles for each permission mode (`chief.permissionMode`'s choices in Settings).
    public var modeTitles: [ChiefPermissionMode: String]

    public init(step: ChiefOnboardingStep, index: Int, count: Int, mode: ChiefPermissionMode, canChooseMode: Bool,
                modeManaged: Bool, autoRoute: Bool, writeFailed: Bool, engine: HomeChiefOnboardingEngine? = nil,
                modeTitles: [ChiefPermissionMode: String] = [:]) {
        self.step = step
        self.index = index
        self.count = count
        self.mode = mode
        self.canChooseMode = canChooseMode
        self.modeManaged = modeManaged
        self.autoRoute = autoRoute
        self.writeFailed = writeFailed
        self.engine = engine
        self.modeTitles = modeTitles
    }

    /// The card's state for `onboarding` now; nil while it does not show. Read inside observation, it follows
    /// every change the card draws (the step, a pick, a setting changed elsewhere).
    /// - Parameter onboarding: The app's Meet Chief.
    @MainActor
    public init?(_ onboarding: ChiefOnboarding) {
        guard onboarding.shows else { return nil }
        self.init(step: onboarding.step, index: onboarding.index, count: onboarding.steps.count, mode: onboarding.mode,
                  canChooseMode: onboarding.canChooseMode, modeManaged: onboarding.modeManaged, autoRoute: onboarding.autoRoute,
                  writeFailed: onboarding.writeFailed, modeTitles: onboarding.modeTitles)
    }

    /// Whether Back shows.
    public var canGoBack: Bool { index > 0 }
    /// Whether the primary button ends it (Start chatting).
    public var isLast: Bool { index == count - 1 }
}
