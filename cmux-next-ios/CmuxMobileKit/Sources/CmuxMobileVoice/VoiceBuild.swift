#if os(iOS) && !DEBUG
import CmuxChiefVoiceCore
import CmuxMobileRealtime
#endif
import Foundation

/// Whether this build carries voice: the microphone, on-device speech and live calls.
///
/// Release builds (Release, Production, TestFlight, TestFlightStaging and AppStore, none of which
/// define `DEBUG`) compile every microphone, speech recognition and recording API out (I56, Aziz
/// 2026-12-03: "remove it everywhere"), so their Info.plist carries no NSMicrophoneUsageDescription,
/// NSSpeechRecognitionUsageDescription or `audio` background mode (project.yml). DEV builds (Debug and
/// Demo) keep voice, behind its developer switch (`UnfinishedFeature.voice`), and get those keys from
/// project.yml's "Voice purpose strings" build phase.
public enum VoiceBuild {
    #if DEBUG
    /// DEV builds: voice is compiled in.
    public static let hasMicrophone = true
    #else
    /// Release builds: nothing records, transcribes or asks for the microphone.
    public static let hasMicrophone = false
    #endif
}

#if os(iOS) && !DEBUG
/// Release's stand-ins for the microphone, the recorder and the transcriber. They never touch an
/// audio API; they only keep ``ChiefVoiceController/live(sources:)`` whole, and every call fails as
/// a denied microphone would.
struct CompiledOutMicrophone: MicrophoneAuthorizing {
    func requestAccess() async -> Bool { false }
}

struct CompiledOutRecorder: VoiceRecording {
    func start(writingTo url: URL) async throws { throw VoiceCallFailure.microphoneDenied }
    func stop() async -> TimeInterval { 0 }
}

struct CompiledOutTranscriber: VoiceTranscribing {
    func transcribe(fileAt url: URL) async throws -> String { throw VoiceCallFailure.microphoneDenied }
}
#endif
