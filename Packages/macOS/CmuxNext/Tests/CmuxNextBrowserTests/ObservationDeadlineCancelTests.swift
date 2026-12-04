import CmuxNextWakeups
import Observation
import Testing

/// `ObservationDeadline.cancel()` ends a wait whose condition never holds, long before its limit, whether the wait
/// started before the cancel or after it (a background tab's record wait, cancelled by the tab's adoption or a newer
/// wait: `BrowserPageRequests.mountPage`).
@MainActor
struct ObservationDeadlineCancelTests {
    @MainActor @Observable final class Flag { var on = false }

    @Test func aWaitCancelledWhileItRunsReturns() async {
        let flag = Flag(), wait = ObservationDeadline(owner: "ObservationDeadlineCancelTests")
        let done = Task { @MainActor in await wait.until({ flag.on }, limit: .seconds(3600)) }
        await Task.yield()
        wait.cancel()
        await done.value
        #expect(!flag.on)
    }

    @Test func aWaitThatStartsAfterItsCancelReturnsAtOnce() async {
        let flag = Flag(), wait = ObservationDeadline(owner: "ObservationDeadlineCancelTests")
        wait.cancel()
        await wait.until({ flag.on }, limit: .seconds(3600))
        #expect(!flag.on)
    }
}
