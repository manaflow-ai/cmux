#if os(iOS) && DEBUG
import Foundation

/// DEBUG only: voice without a microphone, for tests and recordings on a simulator.
/// `CMUX_MOBILE_VOICE_CONTROL_SCRIPT` holds the sentences, one per line, each "said" word by word; the rest
/// of voice (understanding, navigation, the bar) is the real one. A line can also be an event:
/// `!denied`, `!offline`, `!model`, `!microphone`, `!interrupted`, `!ready`, `!wait SECONDS`, or
/// `!cut WORDS` (words that start and are cut off by the next line, as a person who changes their mind).
/// With `CMUX_MOBILE_VOICE_CONTROL_STEPS=1` the next sentence waits for the test's `RigSignal.post("voice-next")`:
/// on a slow machine a clock would speak over a page still opening, or leave one the test is still reading.
@MainActor
final class ScriptedVoiceListener: VoiceListening {
    private let lines: [String]
    private var speaking: Task<Void, Never>?
    /// The next line to say, kept across a pause: the script goes on after the background, not over.
    private static var next = 0
    private static let steps = ProcessInfo.processInfo.environment["CMUX_MOBILE_VOICE_CONTROL_STEPS"] == "1"
    /// The test's signals, for the listener that is speaking now.
    private static var signals: AsyncStream<Void>.Continuation?
    private static var observing = false

    static func requested(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String]? {
        guard let script = environment["CMUX_MOBILE_VOICE_CONTROL_SCRIPT"], !script.isEmpty else { return nil }
        return script.split(separator: "\n").map(String.init)
    }

    init(lines: [String]) {
        self.lines = lines
    }

    func start() -> AsyncStream<VoiceHeard> {
        let (stream, sink) = AsyncStream.makeStream(of: VoiceHeard.self)
        let (steps, signals) = AsyncStream.makeStream(of: Void.self)
        Self.signals = signals
        Self.observeSignals()
        speaking = Task { [lines] in
            defer { sink.finish() }
            try? await Task.sleep(for: .milliseconds(700))
            if !lines.indices.contains(Self.next) || !lines[Self.next].hasPrefix("!") { sink.yield(.ready) }
            while lines.indices.contains(Self.next), !Task.isCancelled {
                let line = lines[Self.next]
                Self.next += 1
                guard await Self.say(line, to: sink, steps: steps) else { return }
            }
            // Silence until stopped.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        }
        return stream
    }

    func stop() {
        speaking?.cancel()
        speaking = nil
    }

    private static func observeSignals() {
        guard steps, !observing else { return }
        observing = true
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { _ = ScriptedVoiceListener.signals?.yield() } }
        }, "dev.cmux.mobile.rig.voice-next" as CFString, nil, .deliverImmediately)
    }

    private static func say(_ line: String, to sink: AsyncStream<VoiceHeard>.Continuation, steps: AsyncStream<Void>) async -> Bool {
        let failures: [String: VoiceFailure] = ["!denied": .microphoneDenied, "!offline": .modelNeedsNetwork, "!model": .modelFailed,
                                                "!microphone": .microphoneFailed]
        if let failure = failures[line] {
            sink.yield(.failed(failure))
            // Still broken when voice tries again.
            next -= 1
            return false
        }
        switch line {
        case "!interrupted": sink.yield(.interrupted)
        case "!ready": sink.yield(.ready)
        case "!downloading": sink.yield(.preparing(0.42))
        case _ where line.hasPrefix("!wait "):
            try? await Task.sleep(for: .seconds(Double(line.dropFirst(6)) ?? 1))
        case _ where line.hasPrefix("!cut "): await speak(String(line.dropFirst(5)), to: sink)
        default:
            await speak(line, to: sink)
            guard !Task.isCancelled else { return false }
            sink.yield(.final(line))
            if Self.steps {
                for await _ in steps { break }
            } else {
                // Long enough to see what it did.
                try? await Task.sleep(for: .milliseconds(3200))
            }
        }
        return !Task.isCancelled
    }

    private static func speak(_ sentence: String, to sink: AsyncStream<VoiceHeard>.Continuation) async {
        var said: [Substring] = []
        for word in sentence.split(separator: " ") {
            said.append(word)
            sink.yield(.partial(said.joined(separator: " ")))
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
        }
    }
}
#endif
