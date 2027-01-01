@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import Testing

@MainActor
struct RemoteLayerPaneFencesFastPathTests {
    private final class StubSource: RemoteLayerFenceSource {
        var nextPort: mach_port_t = 100
        var invalidations = 0
        var identity: ObjectIdentifier { ObjectIdentifier(self) }
        func createFencePort() -> mach_port_t {
            nextPort += 1
            return nextPort
        }
        func invalidateFences() { invalidations += 1 }
    }

    private final class StubSink: RemoteLayerFenceSink {
        var sentNumbers: [UInt64] = []
        func send(_ fence: mach_port_t, number: UInt64, deadline: UInt64) -> Bool {
            sentNumbers.append(number)
            return true
        }
    }

    @Test func resizedPrunesInPlaceAndRecordsHelperLag() {
        let source = StubSource()
        let sink = StubSink()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: sink, answers: answers, clock: ManualClock())

        let deadline = DispatchTime.now().uptimeNanoseconds + 16_000_000
        let f1 = fences.fence(from: source, deadline: deadline)
        let f2 = fences.fence(from: source, deadline: deadline)
        let f3 = fences.fence(from: source, deadline: deadline)
        #expect(f1 == 1 && f2 == 2 && f3 == 3)
        #expect(fences.trackedSentCount == 3)

        // Resized carrying fence 2 drops fence 2 and older fence 1, keeping fence 3.
        let committed = DispatchTime.now().uptimeNanoseconds + 5_000_000
        fences.resized(RemoteLayerMessage.Resized(width: 400, height: 300, fence: 2, committed: committed))
        #expect(fences.carried == 1)
        #expect(fences.helperLag.count == 1)
        #expect(fences.trackedSentCount == 1)

        // Resized carrying fence 3 clears the last entry in-place without dictionary reallocation.
        fences.resized(RemoteLayerMessage.Resized(width: 420, height: 300, fence: 3, committed: committed + 1_000_000))
        #expect(fences.carried == 2)
        #expect(fences.helperLag.count == 2)
        #expect(fences.trackedSentCount == 0)

        fences.end()
    }
}
