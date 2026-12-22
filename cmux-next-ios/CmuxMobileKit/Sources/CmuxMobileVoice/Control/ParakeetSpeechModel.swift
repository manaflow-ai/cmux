#if os(iOS) && DEBUG
import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// NVIDIA's open Parakeet Realtime EOU (120M) on the Neural Engine, through FluidAudio: words come as they are
/// said, and the model itself hears when a sentence ends. Speech never leaves the phone; the model's files
/// (about 215 MB) are fetched once, at a fixed revision. The numbers behind the choice: plans/cmux-next/voice-control.md.
actor ParakeetSpeechModel: VoiceSpeechModel {
    /// The weights are pinned: what runs on a phone changes in review, not when their repository does.
    private static let revision = ["FluidInference/parakeet-realtime-eou-120m-coreml": "40a23f4c0b333aa17ad8c0f2ea47ec2347f2f355"]
    /// How long the model must hear an end before the words count as said.
    private static let endOfSentenceMilliseconds = 320

    private let recognizer: StreamingEouAsrManager
    private var loading: Task<Void, any Error>?
    private var last = ""

    init() {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        recognizer = StreamingEouAsrManager(configuration: configuration, chunkSize: .ms320, eouDebounceMs: Self.endOfSentenceMilliseconds)
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        // One load, whoever waits: stopping voice while the files come leaves them coming for next time.
        let task = loading ?? Task { [recognizer] in
            ModelRegistry.revisionOverrides = Self.revision
            try await recognizer.loadModels(to: Self.folder(), progressHandler: { progress($0.fractionCompleted) })
        }
        loading = task
        do {
            try await task.value
        } catch {
            loading = nil
            throw Self.isOffline(error) ? VoiceModelNeedsNetwork() : error
        }
        try Task.checkCancellation()
        await reset()
    }

    func hear(_ samples: [Float]) async throws -> [VoiceWords] {
        guard let sound = Self.buffer(samples) else { return [] }
        _ = try await recognizer.process(audioBuffer: sound)
        let words = await recognizer.getPartialTranscript().trimmingCharacters(in: .whitespacesAndNewlines)
        if await recognizer.eouDetected {
            last = ""
            // Keeps the sound since the end was heard, so words said straight after are not lost.
            try await recognizer.rearm(keepTranscript: false)
            return words.isEmpty ? [] : [.final(words)]
        }
        guard words != last else { return [] }
        last = words
        return words.isEmpty ? [] : [.partial(words)]
    }

    /// 16 kHz mono samples as the recognizer takes them.
    private static func buffer(_ samples: [Float]) -> sending AVAudioPCMBuffer? {
        guard !samples.isEmpty, let format = VoiceSoundConverter.format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let room = buffer.floatChannelData?[0] else { return nil }
        room.update(from: samples, count: samples.count)
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    func reset() async {
        last = ""
        await recognizer.reset()
    }

    /// Beside the app's own data and out of its backup: the files can be fetched again.
    private static func folder() throws -> URL {
        var folder = URL.applicationSupportDirectory.appending(path: "voice-model", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    private static func isOffline(_ error: any Error) -> Bool {
        if case DownloadError.downloadFailed(_, let underlying) = error { return isOffline(underlying) }
        return (error as? URLError).map { [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dataNotAllowed].contains($0.code) } ?? false
    }
}
#endif
