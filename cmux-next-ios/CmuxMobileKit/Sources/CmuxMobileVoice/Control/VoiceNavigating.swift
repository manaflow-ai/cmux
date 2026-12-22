import Foundation

/// The app as voice may drive it: what the screen offers, and one way to act, taking only the allowlist
/// (``VoiceCommand``). The shell implements it (`ShellVoiceNavigator`); tests use a recording one.
@MainActor
public protocol VoiceNavigating: AnyObject {
    /// What can be asked for now. Read once per spoken command.
    func offers() -> VoiceOffers
    func perform(_ request: VoiceRequest) async -> VoiceResult
}

/// What a command did, for the bar. Nothing is ever spoken.
public enum VoiceResult: Hashable, Sendable {
    /// Done, in a few words ("Terminal settings").
    case done(String)
    /// It could not be done, and why.
    case unavailable(String)
    /// The request fits several things: the person picks one.
    case choose([VoiceRequest])
}
