import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// A router's limits count the time in which the main thread could serve the request, and nothing else
/// (`ControlRouter.Configuration.uncountedMainThreadTime`). In the full package run 32 tests failed at
/// `browser.open_split`'s fixed 20 s while 874 tests waited for one main thread.
@Suite(.timeLimit(.minutes(1))) struct ControlLimitCountsFreeMainTimeTests {
    /// A router whose `probe.hangs` never answers, with its own short limit as `browser.open_split` has one.
    private func router(limit: Duration, counting time: MainThreadEngineStart) -> ControlRouter {
        var configuration = ControlRouter.Configuration()
        configuration.uncountedMainThreadTime = time
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: configuration)
        router.register([ControlMethod.async("probe.hangs") { _ in
            try await Task.sleep(for: .seconds(3600))
            return .null
        }.withLimit { _, _ in limit }])
        return router
    }

    private final class Answered: Sendable { let flag = Mutex(false) }

    private func code(_ result: Result<JSONValue, ControlError>) -> String? {
        guard case .failure(let error) = result else { return nil }
        return error.code
    }

    @Test func timeWhileTheMainThreadServesOthersIsNotTheRequests() async {
        let time = MainThreadEngineStart(credit: .seconds(60))
        let router = router(limit: .milliseconds(100), counting: time)
        let busy: Duration = .milliseconds(600)
        async let others: Void = time.counting { try? await Task.sleep(for: busy) }
        while !time.isRunning { await Task.yield() }
        let started = ContinuousClock.now
        let result = await router.handle(ControlRequest(id: "1", method: "probe.hangs", params: [:]))
        await others
        #expect(code(result) == "timeout")
        #expect(ContinuousClock.now - started >= .milliseconds(500), "the 100 ms ran while the main thread served others")
    }

    @Test func aMethodThatNeverAnswersTimesOutByNameOnTheTestsOwnClock() async {
        let router = router(limit: .milliseconds(100), counting: MainThreadQueue.time)
        let result = await router.handle(ControlRequest(id: "1", method: "probe.hangs", params: [:]))
        #expect(code(result) == "timeout")
        guard case .failure(let error) = result else { return }
        #expect(error.message.contains("probe.hangs"))
    }

    /// The main thread is just as busy as in the first test, but with the request's own work: that is its time.
    /// The step ends when the router answered, so a request that is not timed out holds for the whole bound.
    @Test func aMethodThatHoldsTheMainThreadItselfTimesOutUnderLoadTolerant() async {
        let queue = MainActorWorkQueue()
        let answered = Answered()
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        router.register([ControlMethod.async("probe.holds") { call in
            try await queue.run(method: call.method, deadline: call.deadline, countingFrom: call.engineStartMark) {
                let bound = ContinuousClock.now + .seconds(5)
                while !answered.flag.withLock({ $0 }), ContinuousClock.now < bound { usleep(1000) }
                return .null
            }
        }.withLimit { _, _ in .milliseconds(100) }])
        let result = await router.handle(ControlRequest(id: "1", method: "probe.holds", params: [:]))
        answered.flag.withLock { $0 = true }
        #expect(code(result) == "timeout", "\(result)")
    }

    /// The wait for an action's work after its handler ran has a limit of its own, on the same clock.
    @Test func anActionThatSettlesWhileTheMainThreadServesOthersAnswers() async {
        let time = MainThreadEngineStart(credit: .seconds(60))
        let router = router(limit: .seconds(1), counting: time)
        let work = Task<ActionWorkFailure?, Never> { try? await Task.sleep(for: .milliseconds(500)); return nil }
        let (busy, free) = AsyncStream.makeStream(of: Void.self)
        async let others: Void = time.counting { for await _ in busy {} }
        while !time.isRunning { await Task.yield() }
        let call = ControlCall(request: ControlRequest(id: "1", method: "action.run", params: [:]), snapshot: router.snapshots.current,
                               connection: ControlConnectionID(rawValue: 1), deadline: .now, engineStartMark: time.mark)
        let settled = await router.settle(ControlActionRun(outcome: .ran, work: [work]), scope: ControlCommandScope(idempotencyKey: nil),
                                          action: "probe", call: call, deadline: .now + .milliseconds(100))
        free.finish()
        await others
        if case .failure(let error) = settled { Issue.record("\(error)") }
    }

    @Test func theAppsRouterCountsEverythingButChromiumsStart() {
        #expect(ControlRouter.Configuration().uncountedMainThreadTime === MainThreadEngineStart.shared)
        #expect(MainThreadEngineStart.shared.credit == MainThreadEngineStart.maxCredit)
    }
}
