#if os(iOS) && DEBUG
import CmuxChiefVoiceCore
import CmuxMobileRealtime
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`, `InActionChiefCaptureUITests`). Unset, nothing changes.
/// - `voice.connect=hang|fail|keyRejected|quota`: the scripted voice-mode link (`CMUX_MOBILE_VOICE_MODE_DEMO`);
/// - `call.connect=hang|fail|keyRejected|quota`: the scripted Chief call link (`CMUX_MOBILE_CALL_DEMO`);
/// - `voicenote.mic=grant|hang|deny`, `voicenote.record=fake|fail`, `voicenote.stop=hang`,
///   `voicenote.transcribe=hang`, `voicenote.deliver=hang|fail`: the voice note's microphone,
///   recorder, transcriber and delivery.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }

    static func hang() async throws {
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        throw CancellationError()
    }

    /// A Realtime link's connect under `key`: hangs, or fails as OpenAI or the network would.
    static func connect(_ key: String, isClosed: @escaping @MainActor () -> Bool) async throws {
        switch mode(key) {
        case "hang"?:
            while await !isClosed(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
            throw CancellationError()
        case "fail"?:
            try await Task.sleep(for: .milliseconds(900))
            throw VoiceCallFailure.network("The audio connection couldn't be set up.")
        case "keyRejected"?:
            try await Task.sleep(for: .milliseconds(900))
            throw VoiceCallFailure.keyRejected
        case "quota"?:
            try await Task.sleep(for: .milliseconds(900))
            throw VoiceCallFailure.quota("Your OpenAI account is out of credit.")
        default: break
        }
    }
}

/// The voice note's microphone under `voicenote.mic`.
struct MockFaultMicrophone: MicrophoneAuthorizing {
    let inner: any MicrophoneAuthorizing
    func requestAccess() async -> Bool {
        switch MockFaults.mode("voicenote.mic") {
        case "grant"?: return true
        case "deny"?: return false
        case "hang"?: try? await MockFaults.hang(); return false
        default: return await inner.requestAccess()
        }
    }
}

/// The voice note's recorder under `voicenote.record` and `voicenote.stop`.
struct MockFaultRecorder: VoiceRecording {
    let inner: any VoiceRecording
    func start(writingTo url: URL) async throws {
        switch MockFaults.mode("voicenote.record") {
        case "fake"?: return
        case "fail"?: throw AudioSessionRecorderError.couldNotStart
        default: try await inner.start(writingTo: url)
        }
    }

    func stop() async -> TimeInterval {
        if MockFaults.mode("voicenote.stop") == "hang" { try? await MockFaults.hang() }
        if MockFaults.mode("voicenote.record") == "fake" { return 4 }
        return await inner.stop()
    }
}

/// The voice note's transcriber under `voicenote.transcribe`.
struct MockFaultTranscriber: VoiceTranscribing {
    let inner: any VoiceTranscribing
    func transcribe(fileAt url: URL) async throws -> String {
        switch MockFaults.mode("voicenote.transcribe") {
        case "hang"?: try await MockFaults.hang(); return ""
        case "text"?: return "Check whether the nightly passed and tell me what failed."
        default: return try await inner.transcribe(fileAt: url)
        }
    }
}
#endif
