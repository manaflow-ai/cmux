import CmuxNextCompat
@testable import CmuxNextControl
import CmuxNextSettings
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

    @Test func theAppsRouterCountsEverythingButChromiumsStart() {
        #expect(ControlRouter.Configuration().uncountedMainThreadTime === MainThreadEngineStart.shared)
        #expect(MainThreadEngineStart.shared.credit == MainThreadEngineStart.maxCredit)
    }
}
