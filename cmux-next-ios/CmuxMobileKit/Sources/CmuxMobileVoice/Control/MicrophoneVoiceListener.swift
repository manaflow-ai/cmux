#if os(iOS) && DEBUG
import AVFoundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "voice-control")

/// Turns sound into words on the phone: the open-source model behind ``MicrophoneVoiceListener``.
protocol VoiceSpeechModel: AnyObject, Sendable {
    /// Loads the model, fetching it the first time (`progress`: the fraction fetched).
    /// The answer names this listener's turn; sound of an earlier turn is dropped.
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws -> Int
    /// More sound (16 kHz mono).
    func hear(_ samples: [Float], turn: Int) async throws -> [VoiceWords]
    /// Forgets the sentence in progress, unless a later turn has begun.
    func reset(turn: Int) async
}

/// What a model hears in a sentence so far, or its end.
enum VoiceWords: Hashable, Sendable {
    case partial(String)
    case final(String)
}

/// The model could not be fetched: this phone has not got it yet and is offline.
struct VoiceModelNeedsNetwork: Error {}

/// The microphone into the speech model. Sound stays in memory, on the phone, only while it is being heard:
/// nothing is written to a file or sent. The audio session is `.record`, so this cannot play anything.
@MainActor
final class MicrophoneVoiceListener: VoiceListening {
    private let model: any VoiceSpeechModel
    private let permission: MicrophonePermission
    private var engine: AVAudioEngine?
    /// This listener's hold on the audio session, while it has one.
    private var claim: Int?
    private var working: Task<Void, Never>?
    private var watching: [Task<Void, Never>] = []
    /// Where the microphone's sound goes, whichever engine brings it.
    private var sound: AsyncStream<[Float]>.Continuation?

    init(model: any VoiceSpeechModel, permission: MicrophonePermission = MicrophonePermission()) {
        self.model = model
        self.permission = permission
    }

    func start() -> AsyncStream<VoiceHeard> {
        let (stream, sink) = AsyncStream.makeStream(of: VoiceHeard.self)
        working = Task { [weak self] in
            await self?.listen(into: sink)
            sink.finish()
        }
        return stream
    }

    func stop() {
        working?.cancel()
        for task in watching { task.cancel() }
        watching = []
        closeMicrophone()
    }

    private func listen(into sink: AsyncStream<VoiceHeard>.Continuation) async {
        guard await permission.requestAccess() else {
            sink.yield(.failed(.microphoneDenied))
            return
        }
        sink.yield(.preparing(nil))
        let turn: Int
        do {
            turn = try await model.prepare { sink.yield(.preparing($0)) }
        } catch is CancellationError {
            return
        } catch is VoiceModelNeedsNetwork {
            sink.yield(.failed(.modelNeedsNetwork))
            return
        } catch {
            log.error("speech model: \(String(describing: error), privacy: .public)")
            sink.yield(.failed(.modelFailed))
            return
        }
        guard !Task.isCancelled else { return }
        let sound: AsyncStream<[Float]>
        do {
            sound = try await openMicrophone()
        } catch is CancellationError {
            closeMicrophone()
            return
        } catch {
            closeMicrophone()
            log.error("microphone: \(String(describing: error), privacy: .public)")
            sink.yield(.failed(.microphoneFailed))
            return
        }
        watchAudio(sink)
        sink.yield(.ready)
        for await samples in sound {
            guard !Task.isCancelled else { break }
            do {
                for words in try await model.hear(samples, turn: turn) {
                    switch words {
                    case .partial(let text): sink.yield(.partial(text))
                    case .final(let text): sink.yield(.final(text))
                    }
                }
            } catch {
                log.error("speech: \(String(describing: error), privacy: .public)")
                sink.yield(.failed(.modelFailed))
                break
            }
        }
        await model.reset(turn: turn)
    }

    /// The microphone's sound as the model takes it.
    private func openMicrophone() async throws -> AsyncStream<[Float]> {
        // A slow moment loses the oldest sound instead of growing without end.
        let (stream, sink) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(64))
        try await startEngine(into: sink)
        return stream
    }

    /// Takes the session and starts a new engine on the microphone there is now (headphones change its format).
    private func startEngine(into sound: AsyncStream<[Float]>.Continuation) async throws {
        stopEngine()
        let claim = try await VoiceAudioLine.shared.claim()
        self.claim = claim
        try Task.checkCancellation()
        self.sound = sound
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let converter = VoiceSoundConverter(from: format) else { throw AudioSessionRecorderError.couldNotStart }
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: Self.tap(converter, sound))
        self.engine = engine
        engine.prepare()
        try engine.start()
    }

    private func stopEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// Off the main actor: the audio thread calls it.
    private nonisolated static func tap(_ converter: VoiceSoundConverter,
                                        _ sink: AsyncStream<[Float]>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            if let sound = converter.convert(buffer) { sink.yield(sound) }
        }
    }

    private func closeMicrophone() {
        stopEngine()
        sound?.finish()
        sound = nil
        guard let claim else { return }
        self.claim = nil
        Task { await VoiceAudioLine.shared.release(claim) }
    }

    /// A phone call or Siri takes the microphone and gives it back; headphones coming or going, or the system's
    /// audio starting over, stop the engine, and a new one goes on from there.
    private func watchAudio(_ sink: AsyncStream<VoiceHeard>.Continuation) {
        for task in watching { task.cancel() }
        watching = [
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification) {
                    guard !Task.isCancelled, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          let type = AVAudioSession.InterruptionType(rawValue: raw) else { continue }
                    switch type {
                    case .began: sink.yield(.interrupted)
                    case .ended: await self?.goOn(sink)
                    @unknown default: break
                    }
                }
            },
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: .AVAudioEngineConfigurationChange) {
                    guard !Task.isCancelled, let self, let engine = self.engine, note.object as? AVAudioEngine === engine else { continue }
                    // Someone else in the app plays or records now: theirs, not ours to take back.
                    guard AVAudioSession.sharedInstance().category == .record else {
                        sink.yield(.failed(.microphoneFailed))
                        continue
                    }
                    await self.goOn(sink)
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: AVAudioSession.mediaServicesWereResetNotification) {
                    guard !Task.isCancelled else { return }
                    await self?.goOn(sink)
                }
            },
        ]
    }

    private func goOn(_ sink: AsyncStream<VoiceHeard>.Continuation) async {
        guard let sound else { return }
        do {
            try await startEngine(into: sound)
            sink.yield(.ready)
        } catch is CancellationError {
            closeMicrophone()
        } catch {
            sink.yield(.failed(.microphoneFailed))
        }
    }
}

/// The app's audio session for listening, off the main thread (taking it can wait on the audio server). A
/// release that comes after a newer claim leaves the session to it.
private actor VoiceAudioLine {
    static let shared = VoiceAudioLine()
    private var claims = 0
    /// The session as it was, for whoever plays next: `.record` left behind would keep a video silent.
    private var before: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?

    func claim() throws -> Int {
        let session = AVAudioSession.sharedInstance()
        if session.category != .record { before = (session.category, session.mode, session.categoryOptions) }
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setActive(true)
        claims += 1
        return claims
    }

    func release(_ claim: Int) {
        let session = AVAudioSession.sharedInstance()
        // Another category: a call or a recording has the session by now.
        guard claim == claims, session.category == .record else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        if let before { try? session.setCategory(before.category, mode: before.mode, options: before.options) }
    }
}

/// The microphone's format to 16 kHz mono floats, in the order the sound came.
final class VoiceSoundConverter: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
    private let converter: AVAudioConverter
    private let ratio: Double

    /// Used by one thread, the audio tap's.
    init?(from input: AVAudioFormat) {
        guard let format = Self.format, let converter = AVAudioConverter(from: input, to: format) else { return nil }
        self.converter = converter
        ratio = format.sampleRate / input.sampleRate
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let format = Self.format, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        nonisolated(unsafe) var given = false
        nonisolated(unsafe) let input = buffer
        var failure: NSError?
        converter.convert(to: out, error: &failure) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : input
        }
        guard failure == nil, out.frameLength > 0, let samples = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
    }
}
#endif
