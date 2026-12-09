public import CmuxNextHomeModel

/// What a click on Meet Chief asks for (``HomeNativeTranscriptView/onChiefOnboarding``); the host runs it on
/// ``ChiefOnboarding``, the Chief's engine or the app.
public enum HomeChiefOnboardingAction: Sendable, Equatable {
    /// Ends it (Debug and capture tours; the chat itself has no such button).
    case next
    /// Kept for the tours' wire; there is no step before the only one.
    case back
    /// Ends it for good.
    case skip
    /// The person picked a harness for Chief's turns (its acpmux id).
    case harness(String)
    /// The person picked a model (nil: Default) of the harness the turns run on.
    case model(String?)
    /// The person picked a model of another harness: both change in one write.
    case engine(harness: String, model: String?)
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
    /// The person sent a message while Meet Chief shows (typed, or a starter prompt): Chief's greeting is kept as
    /// the chat's first messages, then the message goes to Chief.
    case send(String)
    /// The person asked to sign in to, or install, a harness (its acpmux id).
    case connect(String)
    /// The person came back to cmux on a Mac with nothing connected (after a sign-in or an install): the startup
    /// check runs again.
    case recheck
    /// DEV: preview a startup state without changing the Chief's engine.
    case simulate(HomeChiefOnboardingSimulation)
    /// "More Settings…" at the base of the model picker: Settings > Chief, where every Chief setting is.
    case moreSettings
}
