import Foundation

/// Why a dictation session could not start or ended early.
public enum DictationFailure: Error, Equatable, Sendable {
    /// The user denied microphone access, or policy restricts it.
    case microphoneAccessDenied
    /// The user denied speech recognition, which the `SFSpeechRecognizer`
    /// fallback needs. SpeechAnalyzer never raises this.
    case speechRecognitionAccessDenied
    /// No on-device recognizer supports the language. Dictation never falls
    /// back to server recognition.
    case onDeviceRecognitionUnavailable(localeIdentifier: String)
    /// Downloading the on-device speech model failed.
    case modelDownloadFailed(String)
    /// The audio engine could not start (no input device, capture error).
    case audioCaptureFailed(String)
    /// The recognizer failed mid-session.
    case transcriptionFailed(String)
    /// Cloud transcription failed with a user-actionable category and sanitized detail.
    case cloudTranscriptionFailed(CloudDictationFailureKind, String)
}

/// Structured category for a cloud dictation failure so the UI shows actionable guidance.
public enum CloudDictationFailureKind: String, Equatable, Sendable {
    case invalidAPIKey
    case rateLimited
    case audioTooLong
    case timedOut
    case contentBlocked
    case requestFailed
}
