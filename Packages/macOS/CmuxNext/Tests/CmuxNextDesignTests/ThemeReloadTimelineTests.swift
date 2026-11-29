@testable import CmuxNextDesign
import Foundation
import Testing

/// theme-live-reload-nightly 2026-11-29T03:55:44Z: one save took 1083 ms to show and the probe
/// could not say whether the app or the sampler spent it. `debug.themes` "reload" stamps each step.
@Suite struct ThemeReloadTimelineTests {
    static func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1000 + seconds) }

    @Test func stampsEachStepOfOneReload() throws {
        let timeline = ThemeReloadTimeline()
        timeline.watcherFired(now: Self.at(0))
        timeline.mark(.main, now: Self.at(0.010))
        timeline.mark(.read, now: Self.at(0.030))
        timeline.repaintCommitted(started: Self.at(0.035), now: Self.at(0.060))
        timeline.mark(.applied, now: Self.at(0.070))
        let entry = try #require(timeline.recent.last)
        let stamps: [ThemeReloadTimeline.Step: Double] = [.watcher: 0, .main: 0.010, .read: 0.030, .repaint: 0.060, .applied: 0.070]
        #expect(entry.at == stamps.mapValues { Self.at($0).timeIntervalSince1970 })
        #expect(abs((entry.repaintMilliseconds ?? 0) - 25) < 0.001)
        #expect(entry.report["repaint_ms"] != nil)
        #expect(entry.report["watcher"] == 1000)
    }

    @Test func foldsEventsWaitingForMainIntoOneReload() {
        let timeline = ThemeReloadTimeline()
        timeline.watcherFired(now: Self.at(0))
        timeline.watcherFired(now: Self.at(0.001))
        timeline.mark(.main, now: Self.at(0.5))
        #expect(timeline.recent.count == 1)
        #expect(timeline.recent[0].coalesced == 1)
        #expect(timeline.recent[0].at[.watcher] == 1000)
        // A save after main took the first opens its own reload.
        timeline.watcherFired(now: Self.at(0.6))
        #expect(timeline.recent.count == 2)
    }

    @Test func ignoresStepsWithNoSaveAndKeepsTheLastFew() {
        let timeline = ThemeReloadTimeline()
        timeline.mark(.read)
        timeline.repaintCommitted(started: Date())
        #expect(timeline.recent.isEmpty)
        for index in 0..<(ThemeReloadTimeline.capacity + 3) {
            timeline.watcherFired(now: Self.at(Double(index)))
            timeline.mark(.applied, now: Self.at(Double(index) + 0.1))
        }
        #expect(timeline.recent.count == ThemeReloadTimeline.capacity)
        #expect(timeline.recent.first?.at[.watcher] == 1003)
    }

    @Test func aRepaintLongAfterTheReadIsNotItsRepaint() {
        let timeline = ThemeReloadTimeline()
        timeline.watcherFired(now: Self.at(0))
        timeline.mark(.read, now: Self.at(0.02))
        timeline.mark(.applied, now: Self.at(0.03))
        timeline.repaintCommitted(started: Self.at(5), now: Self.at(5.01))
        #expect(timeline.recent[0].at[.repaint] == nil)
    }
}
