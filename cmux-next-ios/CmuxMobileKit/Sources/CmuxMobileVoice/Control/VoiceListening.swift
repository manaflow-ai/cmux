import Foundation

/// What the microphone and the on-device model say.
public enum VoiceHeard: Hashable, Sendable {
    /// The model is being fetched or loaded; the fraction when it is known.
    case preparing(Double?)
    /// Listening.
    case ready
    /// Words so far of the sentence being said.
    case partial(String)
    /// A finished sentence.
    case final(String)
    /// A phone call, Siri or another app took the microphone; ``ready`` follows when it is back.
    case interrupted
    /// It cannot listen; the stream ends.
    case failed(VoiceFailure)
}

/// Why voice cannot listen.
public enum VoiceFailure: Hashable, Sendable {
    /// The microphone is off for cmux in iOS Settings.
    case microphoneDenied
    /// The model is not on this phone yet and there is no network to fetch it.
    case modelNeedsNetwork
    /// The model did not load.
    case modelFailed
    /// The microphone did not start.
    case microphoneFailed
}

/// Hears speech and writes it down, on the phone. Audio never leaves it and nothing is kept.
@MainActor
public protocol VoiceListening: AnyObject {
    /// Starts listening; the stream ends after ``stop()`` or a failure.
    func start() -> AsyncStream<VoiceHeard>
    /// Stops and gives the microphone back.
    func stop()
}
