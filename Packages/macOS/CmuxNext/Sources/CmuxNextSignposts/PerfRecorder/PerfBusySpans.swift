#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextCompat
import CoreFoundation
import Foundation

/// The flight recorder's main-thread busy spans (``PerfRecorder``): from the main run loop waking (or entering) to it
/// going to sleep, across nested runs and the event dispatch between them. A span longer than
/// ``PerfRecorder/busyThresholdNanos`` is a ``PerfEvent/Kind/busy`` record and a `stall.busy_turn` signpost event.
///
/// Its time is split by the run-loop stage it was in: `wake` (what woke the loop: a timer, the main queue, a port),
/// `timers` and `sources` (the loop's own stages), `event` (outside the loop: AppKit dispatching the event a run
/// returned, or a nested run's caller), `loop` (after a run's entry) and `display` (from before-waiting to sleep:
/// AppKit's layout and display and Core Animation's commit). The record names the stage that took most of it. No
/// stack is taken: a short span costs seven observer calls a turn and no allocation.
@MainActor
public final class PerfBusySpans {
    private enum Stage: Int, CaseIterable {
        case wake, timers, sources, event, loop, display

        var label: String {
            switch self {
            case .wake: "wake"
            case .timers: "timers"
            case .sources: "sources"
            case .event: "event"
            case .loop: "loop"
            case .display: "display"
            }
        }
    }

    private var observers: [MainRunLoopObserver] = []
    private let recorder: PerfRecorder
    /// When the span began (0: asleep), the stage it is in and since when, and the time of each stage so far.
    private var began: UInt64 = 0
    private var stage = Stage.wake
    private var stageAt: UInt64 = 0
    private var times = [UInt64](repeating: 0, count: Stage.allCases.count)

    /// Observes the main run loop for `recorder` (``PerfRecorder/start(directory:launch:header:)`` makes one and keeps
    /// it for the launch).
    init(recorder: PerfRecorder) {
        self.recorder = recorder
        let order = CFIndex.min
        observers = [
            MainRunLoopObserver(activities: [.afterWaiting], order: order) { [weak self] _ in self?.awake(.wake) },
            MainRunLoopObserver(activities: [.entry], order: order) { [weak self] _ in self?.awake(.loop) },
            MainRunLoopObserver(activities: [.beforeTimers], order: order) { [weak self] _ in self?.enter(.timers) },
            MainRunLoopObserver(activities: [.beforeSources], order: order) { [weak self] _ in self?.enter(.sources) },
            MainRunLoopObserver(activities: [.exit], order: CFIndex.max, drawsNothingAfterCommit: true) { [weak self] _ in
                self?.enter(.event)
            },
            MainRunLoopObserver(activities: [.beforeWaiting], order: order) { [weak self] _ in self?.enter(.display) },
            // After every other before-waiting observer, Core Animation's commit included: the loop sleeps next.
            MainRunLoopObserver(activities: [.beforeWaiting], order: CFIndex.max, drawsNothingAfterCommit: true) { [weak self] _ in
                self?.asleep()
            },
        ]
    }

    /// The loop woke (`wake`) or a run began (`loop`): a span begins if none is on.
    private func awake(_ next: Stage) {
        let now = DispatchTime.now().uptimeNanoseconds
        if began == 0 {
            began = now
            stage = next
            stageAt = now
            for index in times.indices { times[index] = 0 }
        } else {
            enter(next, at: now)
        }
    }

    private func enter(_ next: Stage, at now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard began != 0 else { return awake(next) }
        times[stage.rawValue] &+= now &- stageAt
        stage = next
        stageAt = now
    }

    /// The loop goes to sleep: the span ends; one over the threshold is recorded.
    private func asleep() {
        guard began != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        times[stage.rawValue] &+= now &- stageAt
        let total = now &- began
        let start = began
        began = 0
        guard total > PerfRecorder.busyThresholdNanos else { return }
        let top = Stage.allCases.max { times[$0.rawValue] < times[$1.rawValue] } ?? .wake
        let (gesture, stepped) = recorder.gestureState(stepSince: start)
        func ms(_ stage: Stage) -> Double { Double(times[stage.rawValue]) / 1_000_000 }
        let milliseconds = Double(total) / 1_000_000
        recorder.record(PerfEvent(time: now, kind: .busy, flags: stepped ? PerfEvent.stepped : 0, gesture: gesture,
                                  a: milliseconds, b: ms(.display), c: ms(.event), d: ms(.wake)), label: top.label)
        Signposter.stall.event(.stallBusyTurn, "ms=\(Int(milliseconds.rounded())) stage=\(top.label) stepped=\(stepped ? 1 : 0)")
    }
}
#endif
