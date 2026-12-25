import CmuxNextCompat
@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// Throwaway: the same hold on a clock that credits any busy main thread, as #88766 did before.
@Suite(.timeLimit(.minutes(1))) struct OwnHoldProbeTests {
    @Test func onAClockThatCreditsOwnWorkTheHoldIsNotRed() async {
        let time = MainThreadEngineStart(credit: .seconds(24 * 3600))
        let poll = Task.detached(priority: .high) {
            while !Task.isCancelled {
                await time.counting { await MainActor.run {} }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { poll.cancel() }
        var configuration = ControlRouter.Configuration()
        configuration.uncountedMainThreadTime = time
        let queue = MainActorWorkQueue()
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: configuration)
        router.register([ControlMethod.async("probe.holds") { call in
            try await queue.run(method: call.method, deadline: call.deadline, countingFrom: call.engineStartMark) {
                usleep(2_000_000)
                return .null
            }
        }.withLimit { _, _ in .milliseconds(100) }])
        let result = await router.handle(ControlRequest(id: "1", method: "probe.holds", params: [:]))
        print("PROBE own hold without the exemption: \(result)")
    }
}
