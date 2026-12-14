@testable import CmuxNextSettings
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
        timeline.mark(.applied, now: Self.at(0.070))
        timeline.mark(.slots, now: Self.at(0.120))
        let entry = try #require(timeline.recent.last)
        let stamps: [ThemeReloadTimeline.Step: Double] = [.watcher: 0, .main: 0.010, .read: 0.030, .applied: 0.070, .slots: 0.120]
        #expect(entry.at == stamps.mapValues { Self.at($0).timeIntervalSince1970 })
        guard case .array(let rows) = timeline.report, case .object(let row) = rows.first else {
            Issue.record("report is not an array of objects")
            return
        }
        #expect(row["watcher"] == .number(1000))
        #expect(row["coalesced"] == .number(0))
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
        #expect(timeline.recent.isEmpty)
        for index in 0..<(ThemeReloadTimeline.capacity + 3) {
            timeline.watcherFired(now: Self.at(Double(index)))
            timeline.mark(.applied, now: Self.at(Double(index) + 0.1))
        }
        #expect(timeline.recent.count == ThemeReloadTimeline.capacity)
        #expect(timeline.recent.first?.at[.watcher] == 1003)
    }

    @Test func stampsNothingOnAnAppliedReloadButALateSlotAnswer() {
        let timeline = ThemeReloadTimeline()
        timeline.watcherFired(now: Self.at(0))
        timeline.mark(.slots, now: Self.at(0.01))  // before applied: not this reload's answer yet
        timeline.mark(.applied, now: Self.at(0.03))
        timeline.mark(.read, now: Self.at(0.04))
        #expect(timeline.recent[0].at[.read] == nil)
        #expect(timeline.recent[0].at[.slots] == nil)
        timeline.mark(.slots, now: Self.at(5))  // past the window
        #expect(timeline.recent[0].at[.slots] == nil)
    }
}
