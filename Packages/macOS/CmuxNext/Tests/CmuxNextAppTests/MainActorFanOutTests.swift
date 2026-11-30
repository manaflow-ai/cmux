import CmuxNextCloudPlace
import Testing

/// `mainActorFanOut` (Cloud access triage, #13325): one slow item holds back only itself, at most
/// `limit` steps run at once, and answers keep the items' order.
@MainActor @Suite struct MainActorFanOutTests {
    @MainActor final class Probe {
        var running = 0, peak = 0
        var finished: [Int] = []
        var slowGate: CheckedContinuation<Void, Never>?
    }

    @Test func aSlowItemHoldsBackOnlyItself() async {
        let probe = Probe()
        let task = Task { @MainActor in
            await mainActorFanOut([0, 1, 2, 3, 4, 5], limit: 2) { item in
                probe.running += 1
                probe.peak = max(probe.peak, probe.running)
                if item == 0 { await withCheckedContinuation { probe.slowGate = $0 } } else { await Task.yield() }
                probe.running -= 1
                probe.finished.append(item)
                return item * 10
            }
        }
        // Every other item finishes while item 0 still waits.
        while probe.finished.count < 5 || probe.slowGate == nil { await Task.yield() }
        #expect(probe.finished.sorted() == [1, 2, 3, 4, 5])
        #expect(probe.peak <= 2)
        probe.slowGate?.resume()
        let answers = await task.value
        #expect(answers == [0, 10, 20, 30, 40, 50])
        #expect(probe.finished.last == 0)
    }

    @Test func emptyAndZeroLimit() async {
        let none = await mainActorFanOut([Int](), limit: 4) { $0 }
        #expect(none.isEmpty)
        let one = await mainActorFanOut([1, 2, 3], limit: 0) { $0 + 1 }
        #expect(one == [2, 3, 4])
    }
}
