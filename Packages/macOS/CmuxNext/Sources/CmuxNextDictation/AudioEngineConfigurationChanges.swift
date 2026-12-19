import AVFoundation
import Foundation

/// Single shared notification stream for `AVAudioEngineConfigurationChange` across
/// dictation engines (`SFSpeechDictationTranscriber`, `SpeechAnalyzerDictationTranscriber`,
/// and `AVAudioEngineCloudCapture`).
enum AudioEngineConfigurationChanges {
    static func notifications() -> NotificationCenter.Notifications {
        NotificationCenter.default.notifications(named: .AVAudioEngineConfigurationChange)
    }
}

/// Captures live microphone buffers into the waveform meter and WAV recording.
/// Tests inject a synthetic implementation to exercise `CloudDictationTranscriber`
/// without hardware audio devices.
public protocol CloudDictationAudioCapturing: Sendable {
    func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws
    func stop() async
}

/// Production microphone capture built on `AVAudioEngine`, with automatic tap recovery
/// when the input device or Bluetooth audio route changes mid-recording.
public actor AVAudioEngineCloudCapture: CloudDictationAudioCapturing {
    private var audioEngine: AVAudioEngine?
    private var configurationChangeTask: Task<Void, Never>?
    private var activeMeter: DictationAudioLevelMeter?
    private var activeRecording: DictationAudioRecording?

    public init() {}

    public func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws {
        configurationChangeTask?.cancel()
        configurationChangeTask = nil
        activeMeter = levelMeter
        activeRecording = recording
        try startEngine(levelMeter: levelMeter, recording: recording)
        observeConfigurationChanges()
    }

    public func stop() async {
        configurationChangeTask?.cancel()
        configurationChangeTask = nil
        activeMeter = nil
        activeRecording = nil
        tearDownEngine()
    }

    private func startEngine(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) throws {
        tearDownEngine()
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw DictationFailure.audioCaptureFailed("no audio input device")
        }
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            levelMeter?.record(buffer)
            recording.record(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw DictationFailure.audioCaptureFailed(error.localizedDescription)
        }
        audioEngine = engine
    }

    private func tearDownEngine() {
        guard let engine = audioEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        audioEngine = nil
    }

    private func observeConfigurationChanges() {
        configurationChangeTask?.cancel()
        // task-owner: stored in configurationChangeTask; cancelled on stop()
        configurationChangeTask = Task<Void, Never> { [weak self] in
            let changes = AudioEngineConfigurationChanges.notifications()
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                await self.restartAfterConfigurationChange()
            }
        }
    }

    private func restartAfterConfigurationChange() {
        guard audioEngine != nil, let recording = activeRecording else { return }
        let meter = activeMeter
        try? startEngine(levelMeter: meter, recording: recording)
    }
}
