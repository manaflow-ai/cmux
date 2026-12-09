public import CmuxNextHomeModel

/// What a click on Meet Chief's card asks for (``HomeNativeTranscriptView/onChiefOnboarding``); the host runs it
/// on ``ChiefOnboarding``, the Chief's engine or the app.
public enum HomeChiefOnboardingAction: Sendable, Equatable {
    /// Continue, or Start chatting on the last step.
    case next
    /// Back to the step before.
    case back
    /// Skip: it ends for good.
    case skip
    /// The person picked a harness for Chief's turns (its acpmux id).
    case harness(String)
    /// The person picked a model (nil: Default).
    case model(String?)
    /// The person picked an effort.
    case effort(String)
    /// The person turned subagent routing on or off.
    case autoRoute(Bool)
    /// The person gave Chief a new name.
    case rename(String)
    /// The person clicked Chief's photo: its settings open, where the photo changes.
    case editPhoto
    /// The person picked a permission mode.
    case choose(ChiefPermissionMode)
    /// The person clicked a "Things to try" prompt: it goes to Chief as their message.
    case starter(String)
    /// The person asked to sign in to harness `id` on this Mac (it is installed).
    case signIn(String)
    /// The person asked to install harness `id` on this Mac.
    case install(String)
    /// DEV: preview a startup check outcome without writing settings.
    case simulate(HomeChiefOnboardingSimulation)
    /// The model picker opened: read the engine again.
    case pickerOpened
    /// More Settings… in the model picker: Settings > Chief.
    case moreSettings
}
