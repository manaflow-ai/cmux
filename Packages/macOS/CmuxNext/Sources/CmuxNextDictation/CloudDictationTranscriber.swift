import AVFoundation
import CmuxEgress
import CmuxNextCompat
public import Foundation
import os

/// Captures live microphone buffers into the waveform meter and WAV recording.
/// Tests inject a synthetic implementation to exercise `CloudDictationTranscriber`
/// without hardware audio devices.
public protocol CloudDictationAudioCapturing: Sendable {
    func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws
    func stop() async
}

/// Production microphone capture built on `AVAudioEngine`.
public actor AVAudioEngineCloudCapture: CloudDictationAudioCapturing {
    private var audioEngine: AVAudioEngine?

    public init() {}

    public func start(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) async throws {
        try startEngine(levelMeter: levelMeter, recording: recording)
    }

    public func stop() async {
        tearDownEngine()
    }

    private func startEngine(levelMeter: DictationAudioLevelMeter?, recording: DictationAudioRecording) throws {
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
}

/// Direct cloud speech-to-text engine conforming to ``SpeechTranscribing``.
///
/// Captures microphone audio via `AVAudioEngine` into a 16 kHz mono 16-bit WAV
/// while feeding cmux's live waveform meter. When the user stops speaking
/// (``finishTranscribing()``), the microphone is released immediately and the WAV
/// is uploaded off the main actor to OpenAI (`gpt-4o-mini-transcribe` with
/// `whisper-1` fallback) or Gemini (`gemini-2.5-flash`). Cancelling
/// (``cancelTranscribing()``) aborts any in-flight upload and discards the audio.
public actor CloudDictationTranscriber: SpeechTranscribing {
    public typealias SendRequest = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "dictation")

    private enum State {
        case idle
        case listening
        case finalizing
        case finished
        case cancelled
    }

    private let credential: CloudDictationCredential
    private let levelMeter: DictationAudioLevelMeter?
    private let audioCapture: any CloudDictationAudioCapturing
    private let sendRequest: SendRequest

    private var state: State = .idle
    private var locale: Locale = .current
    private var recording: DictationAudioRecording?
    private var continuation: AsyncThrowingStream<DictationTranscriptionEvent, any Error>.Continuation?
    private var uploadTask: Task<Void, Never>?

    /// Cloud transcription uploads and runs remote inference after stop, so
    /// ``DictationSession`` waits longer than on-device flush's 3-second budget.
    public nonisolated var flushDeadline: Duration? { .seconds(35) }

    /// Default gated network sender routed through `CmuxEgress`.
    public static func defaultSendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = CmuxEgress.shared(site: "CmuxNextDictation.CloudDictationTranscriber")
        return try await session.data(for: request)
    }

    public init(
        credential: CloudDictationCredential,
        levelMeter: DictationAudioLevelMeter? = nil,
        audioCapture: (any CloudDictationAudioCapturing)? = nil,
        sendRequest: SendRequest? = nil
    ) {
        self.credential = credential
        self.levelMeter = levelMeter
        self.audioCapture = audioCapture ?? AVAudioEngineCloudCapture()
        self.sendRequest = sendRequest ?? Self.defaultSendRequest
    }

    public func transcribe(locale: Locale) async throws -> AsyncThrowingStream<DictationTranscriptionEvent, any Error> {
        guard state == .idle else {
            throw CancellationError()
        }
        self.locale = locale
        let recording = DictationAudioRecording()
        self.recording = recording
        let (stream, continuation) = AsyncThrowingStream<DictationTranscriptionEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        self.continuation = continuation

        do {
            try await audioCapture.start(levelMeter: levelMeter, recording: recording)
        } catch let failure as DictationFailure {
            recording.discard()
            self.recording = nil
            self.continuation = nil
            throw failure
        } catch {
            recording.discard()
            self.recording = nil
            self.continuation = nil
            throw DictationFailure.audioCaptureFailed(error.localizedDescription)
        }

        if state == .cancelled {
            await audioCapture.stop()
            recording.discard()
            self.recording = nil
            self.continuation = nil
            throw CancellationError()
        }

        state = .listening
        Self.logger.info("dictation engine: cloud (\(self.credential.provider.rawValue, privacy: .public))")
        return stream
    }

    public func finishTranscribing() async {
        switch state {
        case .idle:
            state = .finished
            finishStream()
            return
        case .listening:
            break
        case .finalizing, .finished, .cancelled:
            return
        }
        state = .finalizing
        await audioCapture.stop()

        // task-owner: stored in uploadTask; cancelled immediately by cancelTranscribing()
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.finalizeAndUpload()
        }
        uploadTask = task
        await task.value
    }

    public func cancelTranscribing() async {
        state = .cancelled
        uploadTask?.cancel()
        uploadTask = nil
        await audioCapture.stop()
        recording?.discard()
        recording = nil
        finishStream()
    }

    private func finalizeAndUpload() async {
        defer { uploadTask = nil }
        guard let activeRecording = recording else {
            state = .finished
            finishStream()
            return
        }
        recording = nil

        let audio = await activeRecording.finish()
        guard state == .finalizing, !Task.isCancelled else {
            cleanupTemporaryFolder(of: audio)
            finishStream()
            return
        }

        guard let audio else {
            if activeRecording.omission == .narrowband {
                failStream(.audioCaptureFailed("audio input sample rate below 16 kHz"))
            } else if activeRecording.omission == .writeFailed {
                failStream(.audioCaptureFailed("could not buffer recorded audio"))
            } else {
                state = .finished
                finishStream()
            }
            return
        }

        do {
            let wavData = try loadWAVData(from: audio)
            guard state == .finalizing, !Task.isCancelled else {
                finishStream()
                return
            }
            let text = try await requestTranscription(wavData: wavData)
            guard state == .finalizing, !Task.isCancelled else {
                finishStream()
                return
            }
            if !text.isEmpty {
                continuation?.yield(.final(text))
            }
            state = .finished
            finishStream()
        } catch is CancellationError {
            finishStream()
        } catch let failure as DictationFailure {
            guard state == .finalizing, !Task.isCancelled else {
                finishStream()
                return
            }
            failStream(failure)
        } catch {
            guard state == .finalizing, !Task.isCancelled else {
                finishStream()
                return
            }
            failStream(.transcriptionFailed(error.localizedDescription))
        }
    }

    private func loadWAVData(from audio: DictationAudio) throws -> Data {
        defer { cleanupTemporaryFolder(of: audio) }
        guard audio.byteCount <= CloudDictationAPI.maxAudioBytes else {
            throw DictationFailure.transcriptionFailed("recording exceeds maximum cloud dictation size")
        }
        if let inline = audio.data {
            return inline
        }
        guard let file = audio.file else {
            throw DictationFailure.audioCaptureFailed("recorded audio unavailable")
        }
        let raw = try Data(blockingContentsOf: file)
        guard raw.count > DictationAudioRecording.headerBytes else {
            throw DictationFailure.audioCaptureFailed("recorded audio is empty")
        }
        let pcmByteCount = raw.count - DictationAudioRecording.headerBytes
        let samples = pcmByteCount / MemoryLayout<Int16>.size
        return DictationAudioRecording.plainHeader(samples: samples) + raw.dropFirst(DictationAudioRecording.headerBytes)
    }

    private func cleanupTemporaryFolder(of audio: DictationAudio?) {
        guard let file = audio?.file else { return }
        try? FileManager.checked.removeItem(at: file.deletingLastPathComponent())
    }

    private func requestTranscription(wavData: Data) async throws -> String {
        switch credential.provider {
        case .openAI:
            return try await transcribeWithOpenAI(wavData: wavData)
        case .gemini:
            return try await transcribeWithGemini(wavData: wavData)
        }
    }

    private func transcribeWithOpenAI(wavData: Data) async throws -> String {
        let primary = try CloudDictationAPI.openAIRequest(
            audioWAV: wavData,
            apiKey: credential.apiKey,
            model: CloudDictationAPI.openAIPrimaryModel,
            locale: locale
        )
        let (data, response) = try await sendRequest(primary)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(status),
           CloudDictationAPI.shouldFallbackOpenAIModel(statusCode: status, data: data) {
            Self.logger.info("dictation cloud openAI fallback: \(CloudDictationAPI.openAIFallbackModel, privacy: .public)")
            let fallback = try CloudDictationAPI.openAIRequest(
                audioWAV: wavData,
                apiKey: credential.apiKey,
                model: CloudDictationAPI.openAIFallbackModel,
                locale: locale
            )
            let (fallbackData, fallbackResponse) = try await sendRequest(fallback)
            try Task.checkCancellation()
            let fallbackStatus = (fallbackResponse as? HTTPURLResponse)?.statusCode ?? 0
            return try CloudDictationAPI.parseOpenAIResponse(data: fallbackData, statusCode: fallbackStatus)
        }
        return try CloudDictationAPI.parseOpenAIResponse(data: data, statusCode: status)
    }

    private func transcribeWithGemini(wavData: Data) async throws -> String {
        let request = try CloudDictationAPI.geminiRequest(
            audioWAV: wavData,
            apiKey: credential.apiKey,
            model: CloudDictationAPI.geminiModel
        )
        let (data, response) = try await sendRequest(request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try CloudDictationAPI.parseGeminiResponse(data: data, statusCode: status)
    }

    private func finishStream() {
        continuation?.finish()
        continuation = nil
    }

    private func failStream(_ failure: DictationFailure) {
        state = .finished
        continuation?.finish(throwing: failure)
        continuation = nil
    }
}
