#if os(iOS)
import Testing
@testable import CmuxMobileVoice

/// Voice control's life: hearing, doing, being interrupted, and everything that can go wrong. The matcher is the
/// real one; the microphone and the app are stand-ins.
@MainActor
struct VoiceControlTests {
    @MainActor
    final class Listener: VoiceListening {
        var sinks: [AsyncStream<VoiceHeard>.Continuation] = []
        private(set) var stops = 0
        func start() -> AsyncStream<VoiceHeard> {
            let (stream, sink) = AsyncStream.makeStream(of: VoiceHeard.self)
            sinks.append(sink)
            return stream
        }
        func stop() {
            stops += 1
            sinks.last?.finish()
        }
        func hears(_ event: VoiceHeard) { sinks.last?.yield(event) }
        var starts: Int { sinks.count }
    }

    @MainActor
    final class App: VoiceNavigating {
        var done: [VoiceRequest] = []
        var result: VoiceResult = .done("ok")
        /// While set, a command waits here as a slow page would.
        var gate: AsyncStream<Void>?
        func offers() -> VoiceOffers { VoiceAllowlistTests.offers }
        func perform(_ request: VoiceRequest) async -> VoiceResult {
            done.append(request)
            if let gate { for await _ in gate {} }
            return result
        }
    }

    let listener = Listener()
    let app = App()

    private func started(sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(600)) }) async -> VoiceControl {
        let control = VoiceControl(sleep: sleep)
        control.install(app, listener: { [listener] in listener })
        control.start()
        listener.hears(.ready)
        await until { control.phase == .listening }
        return control
    }

    /// Waits for the work a sentence starts, some of it off the main actor. The deadline only ends a failure.
    private func until(_ condition: () -> Bool, _ line: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        #expect(condition(), sourceLocation: line)
    }

    @Test func hearsDoesAndShows() async {
        let control = await started()
        listener.hears(.partial("open web"))
        await until { control.phase == .hearing("open web") }
        app.result = .done("Web dashboard")
        listener.hears(.final("Open web dashboard."))
        await until { control.phase == .done("Web dashboard") }
        #expect(app.done.map(\.command) == [.openWorkspace])
        #expect(control.heard == "Open web dashboard.")
    }

    @Test func severalCommandsInOneBreathRunInOrder() async {
        let control = await started()
        listener.hears(.final("open web dashboard and then scroll to the bottom"))
        await until { app.done.count == 2 }
        #expect(app.done.map(\.command) == [.openWorkspace, .scrollBottom])
        #expect(control.isOn)
    }

    /// Barge-in: words said while a command runs stop what is left of it.
    @Test func newSpeechInterruptsWhatIsRunning() async {
        let control = await started()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        app.gate = gate
        listener.hears(.final("open web dashboard and then scroll to the bottom"))
        await until { app.done.count == 1 }
        listener.hears(.partial("no"))
        await until { control.phase == .hearing("no") }
        open.finish()
        app.gate = nil
        listener.hears(.final("open billing service"))
        await until { app.done.count == 2 }
        #expect(app.done.map { $0.target?.id } == ["w1", "w2"])
        for _ in 0..<50 { await Task.yield() }
        #expect(app.done.count == 2, "the interrupted command's second half must not run")
    }

    @Test func aHarmfulRequestReachesNothing() async {
        let control = await started()
        listener.hears(.final("open web dashboard and delete it"))
        await until { if case .refused = control.phase { true } else { false } }
        #expect(app.done.isEmpty)
    }

    @Test func aChoiceIsPickedByVoiceOrTouch() async {
        let control = await started()
        let offered = [VoiceRequest(.newTabOfKind, target: VoiceNamed(id: "terminal", name: "Terminal")),
                       VoiceRequest(.newTabOfKind, target: VoiceNamed(id: "browser", name: "Browser"))]
        app.result = .choose(offered)
        listener.hears(.final("new tab"))
        await until { control.phase == .choosing(offered) }
        app.result = .done("Browser")
        listener.hears(.final("the second one"))
        await until { control.phase == .done("Browser") }
        #expect(app.done.last == offered[1])

        app.result = .choose(offered)
        listener.hears(.final("new tab"))
        await until { control.phase == .choosing(offered) }
        control.choose(VoiceRequest(.goBack))
        #expect(control.phase == .choosing(offered), "only an offered choice is taken")
        control.choose(offered[0])
        await until { app.done.last == offered[0] }
    }

    @Test func notUnderstoodDoesNothingAndSaysSo() async {
        let control = await started()
        listener.hears(.final("the weather is lovely"))
        await until { control.phase == .unsure("the weather is lovely") }
        #expect(app.done.isEmpty)
        listener.hears(.final("  "))
        await until { control.phase == .listening }
    }

    @Test func theMicrophoneIsOffInTheBackgroundAndBehindTheLock() async {
        let control = await started()
        control.set(.background, true)
        #expect(control.phase == .paused)
        #expect(listener.stops == 1)
        control.set(.locked, true)
        control.set(.background, false)
        #expect(listener.starts == 1, "still locked")
        control.said("open web dashboard")
        #expect(app.done.isEmpty)
        control.set(.locked, false)
        #expect(listener.starts == 2)
        listener.hears(.ready)
        await until { control.phase == .listening }
        control.stop()
        #expect(listener.stops >= 2)
        #expect(control.phase == .off)
    }

    @Test func aPhoneCallPausesIt() async {
        let control = await started()
        listener.hears(.interrupted)
        await until { control.phase == .paused }
        listener.hears(.ready)
        await until { control.phase == .listening }
    }

    /// A call pauses voice, the app locks, the call ends: the listener must not open the microphone behind the lock.
    @Test func aCallThatEndsBehindTheLockLeavesTheMicrophoneOff() async {
        let control = await started()
        listener.hears(.interrupted)
        await until { control.phase == .paused }
        control.set(.locked, true)
        #expect(listener.stops == 1, "the waiting listener is let go")
        listener.hears(.ready)
        listener.hears(.final("open web dashboard"))
        for _ in 0..<200 { await Task.yield() }
        #expect(control.phase == .paused)
        #expect(app.done.isEmpty)
        control.set(.locked, false)
        #expect(listener.starts == 2)
    }

    /// Nothing to press: it tries again by itself, waits longer each time, and gives up in the end. Only a denied
    /// microphone waits for the person.
    @Test(arguments: [VoiceFailure.modelNeedsNetwork, .modelFailed, .microphoneFailed])
    func aFailureSaysWhyAndIsTriedAgain(_ failure: VoiceFailure) async {
        let control = await started(sleep: { if $0 >= VoiceControl.quiet { try await Task.sleep(for: .seconds(600)) } })
        #expect(!VoiceControlText.failure(failure).title.isEmpty)
        listener.hears(.failed(failure))
        await until { listener.starts == 2 }
        #expect(control.phase == .failed(failure), "the reason stays up while it tries")
        listener.hears(.preparing(nil))
        listener.hears(.ready)
        await until { control.phase == .listening }
        for start in 3...(2 + VoiceControl.retries) {
            listener.hears(.failed(failure))
            await until { listener.starts == start }
        }
        listener.hears(.failed(failure))
        for _ in 0..<200 { await Task.yield() }
        #expect(listener.starts == 2 + VoiceControl.retries, "no trying without end")
        #expect(control.phase == .failed(failure))
    }

    @Test func aFailureWaitsInTheBackgroundAndIsTriedOnReturn() async {
        let control = await started()
        listener.hears(.failed(.modelNeedsNetwork))
        await until { control.phase == .failed(.modelNeedsNetwork) }
        control.set(.background, true)
        #expect(control.phase == .failed(.modelNeedsNetwork), "the reason stays up")
        #expect(listener.starts == 1)
        control.set(.background, false)
        #expect(listener.starts == 2)
    }

    @Test func aDeniedMicrophoneWaitsForThePerson() async {
        let control = await started(sleep: { if $0 >= VoiceControl.quiet { try await Task.sleep(for: .seconds(600)) } })
        listener.hears(.failed(.microphoneDenied))
        await until { control.phase == .failed(.microphoneDenied) }
        for _ in 0..<200 { await Task.yield() }
        #expect(listener.starts == 1)
        #expect(control.phase == .failed(.microphoneDenied))
    }

    /// The quiet is counted while it listens. A person reading the microphone question, or a slow download of
    /// the model, is not quiet: voice went off by itself behind a question left up for five minutes.
    @Test func aLongSilenceTurnsItOffAndGettingReadyIsNoSilence() async {
        let control = VoiceControl(sleep: { duration in
            if duration < VoiceControl.quiet { try await Task.sleep(for: .seconds(600)) }
        })
        control.install(app, listener: { [listener] in listener })
        control.start()
        listener.hears(.preparing(0.5))
        await until { control.phase == .preparing(0.5) }
        for _ in 0..<200 { await Task.yield() }
        #expect(control.phase == .preparing(0.5))
        listener.hears(.ready)
        await until { control.phase == .off }
        #expect(listener.stops >= 1)
    }

    @Test func voiceEndsByVoiceSignOutAndTheSwitch() async {
        let control = await started()
        listener.hears(.final("stop listening"))
        await until { control.phase == .off }
        control.start()
        #expect(control.isOn)
        control.install(nil, listener: nil)
        #expect(control.phase == .off)
        control.start()
        #expect(control.phase == .off, "nothing to drive, nothing to hear")
    }

    @Test func itTakesTheMicrophoneFromACallFirst() {
        let control = VoiceControl()
        var ended = 0
        control.endOtherAudio = { ended += 1 }
        control.install(app, listener: { [listener] in listener })
        control.start()
        #expect(ended == 1)
        control.stop()
    }
}
#endif
