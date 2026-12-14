public import Foundation

/// A speech-to-text engine driving one dictation session.
///
/// ``OnDeviceDictationTranscriber`` is the production engine (SpeechAnalyzer,
/// falling back to `SFSpeechRecognizer` on device). A cloud engine (a
/// transcription API with the user's own key) would be another conformance.
/// Tests yield scripted ``DictationTranscriptionEvent`` values.
///
/// An instance runs at most one session: ``transcribe(locale:)`` starts
/// capture and recognition and returns the event stream;
/// ``finishTranscribing()`` stops capture, flushes pending final results into
/// the stream, and ends it.
public protocol SpeechTranscribing: Sendable {
    /// Starts capturing microphone audio and transcribing it.
    ///
    /// - Returns: The live event stream. It ends after
    ///   ``finishTranscribing()`` completes the flush, or throws a
    ///   ``DictationFailure``.
    func transcribe(locale: Locale) async throws -> AsyncThrowingStream<DictationTranscriptionEvent, any Error>

    /// Stops capture, releases the microphone, finalizes the in-flight
    /// hypothesis, then ends the event stream. Safe to call at any time,
    /// including before ``transcribe(locale:)``.
    func finishTranscribing() async

    /// Aborts capture and discards any in-flight work (such as a cloud upload)
    /// without flushing final text. Safe to call at any time.
    func cancelTranscribing() async

    /// Optional override for how long ``DictationSession/stop()`` waits after
    /// ``finishTranscribing()`` before timing out. `nil` uses the session default.
    var flushDeadline: Duration? { get }
}

public extension SpeechTranscribing {
    var flushDeadline: Duration? { nil }

    func cancelTranscribing() async {
        await finishTranscribing()
    }
}
