import AppKit
import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite(.serialized)
struct HomeChiefAutomationRowsCacheTests {
    private func makeAutomation(_ id: String, paused: Bool = false) -> ChiefAutomation {
        ChiefAutomation(id: id, name: "Check \(id)", prompt: "Run check",
                        trigger: .schedule(cron: "0 9 * * *"), paused: paused, nextMs: 1_793_120_400_000)
    }

    @Test func showSkipsRedundantRebuildsAndInvalidatesOnChangeScaleOrDrift() {
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, nil)

        let rows = HomeChiefAutomationRows(width: 320)
        var rebuilds = 0
        rows.onRebuild = { rebuilds += 1 }

        // Already showing empty state from init; repeat empty show is a cache hit.
        rows.show([])
        #expect(rebuilds == 0)

        let list = [makeAutomation("au1"), makeAutomation("au2", paused: true)]
        rows.show(list)
        #expect(rebuilds == 1)
        #expect(rows.arrangedSubviews.count == 2)

        // Identical list is a cache hit.
        rows.show(list)
        #expect(rebuilds == 1)

        // Changing paused state invalidates the cache.
        let updated = [makeAutomation("au1", paused: true), makeAutomation("au2", paused: true)]
        rows.show(updated)
        #expect(rebuilds == 2)

        // Changing Typography.userScale invalidates the cache.
        design.setOverride(.chromeFontSize, Metrics.tokens.bodySize + 2)
        rows.show(updated)
        #expect(rebuilds == 3)
        rows.show(updated)
        #expect(rebuilds == 3)

        // External arrangedSubviews clearance invalidates the cache and restores rows.
        for view in rows.arrangedSubviews {
            rows.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rows.show(updated)
        #expect(rebuilds == 4)
        #expect(rows.arrangedSubviews.count == 2)
    }
}
