import AppKit
import CmuxNextActions
@testable import CmuxNextFocusUI
import Testing

@MainActor
@Suite
struct ActionLatencyHUDCacheTests {
    @Test func textAndRenderCacheSkipUnchangedRebuilds() {
        let monitor = ActionBudgetMonitor()
        monitor.record(monitor.intern("fast"), .key, start: 0, end: 2_000_000, inputAgeMilliseconds: -1, outcome: .committed)
        let hud = ActionLatencyHUD(monitor: monitor)
        hud.show(over: nil)
        defer { hud.close() }

        #expect(hud.textBuildCount == 1)
        #expect(hud.renderApplyCount == 1)

        _ = hud.text
        _ = hud.text
        hud.show(over: nil)
        #expect(hud.textBuildCount == 1)
        #expect(hud.renderApplyCount == 1)

        hud.add(ActionTimingSample(
            sequence: 99,
            id: "slow",
            entrypoint: .pointer,
            startUptimeNanos: 0,
            nanos: 30_000_000,
            inputAgeMilliseconds: -1,
            outcome: .committed
        ))
        #expect(hud.textBuildCount == 2)
        #expect(hud.renderApplyCount == 2)
    }
}
