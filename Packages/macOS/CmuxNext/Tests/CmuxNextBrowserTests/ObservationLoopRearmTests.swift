@testable import CmuxNextBrowser
import Observation
import Testing

@MainActor @Observable private final class LoopSetting { var value = 0 }
@MainActor @Observable private final class LoopMemoSignal { var epoch = 0 }

/// An `ObservationLoop` keeps one tracking armed. One write can call a tracking's `onChange` twice: the loop read a
/// setting and a memo's signal, and the memo's own tracking of that setting bumps the signal inside the setting's
/// will-set (`TokenMemo.drop`). Each call queued a re-arm, so the loop had two trackings after one such write, four
/// after the next. A few density changes with an address bar on screen kept the main thread busy for minutes.
///
/// Which tracking the will-set calls first depends on the run's hash seed, so one write wakes the loop twice only when a
/// memo's tracking comes before the loop's. Three memo trackings a write and ten writes make a run with no double wake
/// unlikely (about 1 in a million).
@MainActor @Suite struct ObservationLoopRearmTests {
    @Test func aWriteThatWakesTheLoopsTrackingTwiceRendersOnce() async {
        let setting = LoopSetting(), signal = LoopMemoSignal()
        var renders = 0
        let loop = ObservationLoop {
            _ = signal.epoch
            _ = setting.value
            renders += 1
        }
        let writes = 10
        for write in 1...writes {
            // Memo trackings of the same setting: the change of each bumps the signal the loop read too.
            for _ in 0..<3 {
                withObservationTracking { _ = setting.value } onChange: { MainActor.assumeIsolated { signal.epoch += 1 } }
            }
            setting.value = write
            for _ in 0..<64 { await Task.yield() }
        }
        #expect(renders == writes + 1, "one render at the start and one for each write, not one for each change call")
        loop.cancel()
    }
}
