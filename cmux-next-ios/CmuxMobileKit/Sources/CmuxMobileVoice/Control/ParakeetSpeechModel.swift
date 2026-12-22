#if os(iOS) && DEBUG
import CoreML
import FluidAudio
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "voice-control")

/// The open-source Parakeet Ultra (0.6B) on the Neural Engine, through FluidAudio, with Silero hearing when
/// someone starts and stops talking. Speech never leaves the phone; the models' files (about 635 MB) are
/// fetched once, at fixed revisions. The numbers behind the choice: plans/cmux-next/voice-control.md.
///
/// Parakeet reads a whole recording, so the sentence so far is read again as it grows (about 50 ms each time)
/// and the words show while they are being said.
actor ParakeetSpeechModel: VoiceSpeechModel {
    /// The weights are pinned: what runs on a phone changes in review, not when their repository does.
    private static let revisions = [
        "FluidInference/parakeet-ultra-coreml": "95eaa59a39d4394f047a4dc5cce480388a60d1b6",
        "FluidInference/parakeet-tdt-0.6b-v3-coreml": "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
        "FluidInference/silero-vad-coreml": "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
    ]

    private struct Loaded: Sendable {
        let words: AsrManager
        let voice: VadManager
    }

    private var loading: Task<Loaded, any Error>?
    private var loaded: Loaded?
    /// Who hears how much of the files has come: the latest to ask.
    private var progress: (@Sendable (Double) -> Void)?
    /// Whose sound this is. A listener that was stopped may still hand over its last piece.
    private var turn = 0
    /// Whether the bar shows words of the sentence in progress.
    private var hasShown = false
    private var sentence = VoiceSentence()
    private var voiceState = VadStreamState.initial()
    /// Sound the voice detector has not had: it takes a fixed amount at a time.
    private var unheard: [Float] = []

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws -> Int {
        self.progress = progress
        // One load, whoever waits: stopping voice while the files come leaves them coming for next time.
        let task = loading ?? Task { try await Self.load { [weak self] done in Task { await self?.came(done) } } }
        loading = task
        do {
            loaded = try await task.value
        } catch {
            loading = nil
            throw Self.isOffline(error) ? VoiceModelNeedsNetwork() : error
        }
        try Task.checkCancellation()
        turn += 1
        forget()
        return turn
    }

    private func came(_ fraction: Double) { progress?(fraction) }

    func hear(_ samples: [Float], turn: Int) async throws -> [VoiceWords] {
        guard let loaded, turn == self.turn else { return [] }
        sentence.add(samples)
        unheard += samples
        while unheard.count >= VadManager.chunkSize {
            let chunk = Array(unheard.prefix(VadManager.chunkSize))
            unheard.removeFirst(VadManager.chunkSize)
            let result = try await loaded.voice.processStreamingChunk(chunk, state: voiceState, config: Self.pauses)
            guard turn == self.turn else { return [] }
            voiceState = result.state
            switch result.event?.kind {
            case .speechStart: sentence.voiceStarted()
            case .speechEnd: sentence.voiceStopped()
            case nil: break
            }
        }
        guard sentence.wantsReading else { return [] }
        let read = try await words(of: sentence.sound, by: loaded.words)
        guard turn == self.turn else { return [] }
        sentence.read(read)
        let words = sentence.words, isOver = sentence.isOver
        if isOver {
            sentence = VoiceSentence()
            // A sentence that ended without quiet leaves the detector inside it: it must hear the next one start.
            voiceState = .initial()
        }
        let wasShown = hasShown
        hasShown = !isOver && (wasShown || !words.isEmpty)
        // Words that came to nothing end too, or the bar keeps showing them.
        if words.isEmpty { return isOver && wasShown ? [.final("")] : [] }
        return [isOver ? .final(words) : .partial(words)]
    }

    func reset(turn: Int) {
        guard turn == self.turn else { return }
        forget()
    }

    private func forget() {
        sentence = VoiceSentence()
        unheard = []
        voiceState = .initial()
        hasShown = false
    }

    private func words(of sound: [Float], by recognizer: AsrManager) async throws -> String {
        guard sound.count >= VoiceSentence.shortest else { return "" }
        var state = TdtDecoderState.make()
        return try await recognizer.transcribe(sound, decoderState: &state, language: .english).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A quarter second of quiet ends a sentence (measured: 0.7 s from the last word to the end, the detector's
    /// own quarter-second steps included).
    private static let pauses = VadSegmentationConfig(minSilenceDuration: 0.25)

    // MARK: Loading

    private static func load(_ progress: @escaping @Sendable (Double) -> Void) async throws -> Loaded {
        ModelRegistry.revisionOverrides = revisions
        let folder = try folder()
        #if targetEnvironment(simulator)
        let units = MLComputeUnits.cpuOnly
        #else
        let units = MLComputeUnits.cpuAndNeuralEngine
        #endif
        let voice = try await VadManager(config: VadConfig(computeUnits: units), modelDirectory: folder)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let words = AsrManager(config: .default)
        try await words.loadModels(recognizer(in: folder, configuration, progress))
        return Loaded(words: words, voice: voice)
    }

    /// Ultra, or v3 (as fast, less sure in noise) on a phone whose Neural Engine cannot run Ultra.
    private static func recognizer(in folder: URL, _ configuration: MLModelConfiguration,
                                   _ progress: @escaping @Sendable (Double) -> Void) async throws -> AsrModels {
        do {
            return try await AsrModels.downloadAndLoad(to: folder.appending(path: "parakeet-ultra-coreml"), configuration: configuration,
                                                       version: .ultra, progressHandler: { progress($0.fractionCompleted) })
        } catch where !isOffline(error) && !(error is CancellationError) {
            log.error("Ultra did not load, trying v3: \(String(describing: error), privacy: .public)")
            return try await AsrModels.downloadAndLoad(to: folder.appending(path: "parakeet-tdt-0.6b-v3-coreml"), configuration: configuration,
                                                       version: .v3, progressHandler: { progress($0.fractionCompleted) })
        }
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
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dataNotAllowed].contains(error.code)
    }
}
#endif
