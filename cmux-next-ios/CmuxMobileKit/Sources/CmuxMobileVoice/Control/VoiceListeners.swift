#if os(iOS) && DEBUG
import Foundation

/// How voice control hears here: the microphone, or a script (`CMUX_MOBILE_VOICE_CONTROL_SCRIPT`) for tests
/// and recordings on a simulator.
@MainActor
public enum VoiceListeners {
    /// A script starts voice by itself, so a recording begins with the bar up.
    public static var startsAtLaunch: Bool { ScriptedVoiceListener.requested() != nil }

    /// One model for the app's life: loading it takes longer than starting the microphone.
    private static let model = ParakeetSpeechModel()

    public static func make() -> any VoiceListening {
        if let lines = ScriptedVoiceListener.requested() { return ScriptedVoiceListener(lines: lines) }
        return MicrophoneVoiceListener(model: model)
    }
}
#endif
