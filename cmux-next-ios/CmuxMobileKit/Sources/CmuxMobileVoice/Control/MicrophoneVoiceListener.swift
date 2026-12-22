#if os(iOS) && DEBUG
import AVFoundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "voice-control")

/// Turns sound into words on the phone: the open-source model behind ``MicrophoneVoiceListener``.
protocol VoiceSpeechModel: AnyObject, Sendable {
    /// Loads the model, fetching it the first time (`progress`: the fraction fetched).
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    /// More sound (16 kHz mono).
    func hear(_ samples: [Float]) async throws -> [VoiceWords]
    /// Forgets the sentence in progress.
    func reset() async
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
    private var watching: Task<Void, Never>?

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
        watching?.cancel()
        closeMicrophone()
    }

    private func listen(into sink: AsyncStream<VoiceHeard>.Continuation) async {
        guard await permission.requestAccess() else {
            sink.yield(.failed(.microphoneDenied))
            return
        }
        sink.yield(.preparing(nil))
        do {
            try await model.prepare { sink.yield(.preparing($0)) }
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
        watchInterruptions(sink)
        sink.yield(.ready)
        for await samples in sound {
            guard !Task.isCancelled else { break }
            do {
                for words in try await model.hear(samples) {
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
        await model.reset()
    }

    /// The microphone's sound as the model takes it.
    private func openMicrophone() async throws -> AsyncStream<[Float]> {
        let claim = try await VoiceAudioLine.shared.claim()
        self.claim = claim
        try Task.checkCancellation()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let converter = VoiceSoundConverter(from: format) else { throw AudioSessionRecorderError.couldNotStart }
        // A slow moment loses the oldest sound instead of growing without end.
        let (stream, sink) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(64))
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: Self.tap(converter, sink))
        engine.prepare()
        try engine.start()
        self.engine = engine
        return stream
    }

    /// Off the main actor: the audio thread calls it.
    private nonisolated static func tap(_ converter: VoiceSoundConverter,
                                        _ sink: AsyncStream<[Float]>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            if let sound = converter.convert(buffer) { sink.yield(sound) }
        }
    }

    private func closeMicrophone() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        guard let claim else { return }
        self.claim = nil
        Task { await VoiceAudioLine.shared.release(claim) }
    }

    /// A phone call or Siri takes the microphone and gives it back; headphones coming or going restart it.
    private func watchInterruptions(_ sink: AsyncStream<VoiceHeard>.Continuation) {
        watching?.cancel()
        watching = Task { [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification) {
                guard !Task.isCancelled, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { continue }
                switch type {
                case .began: sink.yield(.interrupted)
                case .ended:
                    do {
                        try AVAudioSession.sharedInstance().setActive(true)
                        try self?.engine?.start()
                        sink.yield(.ready)
                    } catch {
                        sink.yield(.failed(.microphoneFailed))
                    }
                @unknown default: break
                }
            }
        }
    }
}

/// The app's audio session for listening, off the main thread (taking it can wait on the audio server). A
/// release that comes after a newer claim leaves the session to it.
private actor VoiceAudioLine {
    static let shared = VoiceAudioLine()
    private var claims = 0

    func claim() throws -> Int {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setActive(true)
        claims += 1
        return claims
    }

    func release(_ claim: Int) {
        guard claim == claims else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
