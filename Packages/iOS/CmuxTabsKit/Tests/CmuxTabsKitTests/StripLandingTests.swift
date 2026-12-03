@testable import CmuxTabsKit
import CoreGraphics
import Foundation
import Testing

struct StripLandingTests {
    @Test func livePagesAreTheActiveOneAndOneEachSide() {
        #expect(StripLivePages.indices(count: 6, active: 2) == [1, 2, 3])
        #expect(StripLivePages.indices(count: 6, active: 0) == [0, 1])
        #expect(StripLivePages.indices(count: 6, active: 5) == [4, 5])
        #expect(StripLivePages.indices(count: 1, active: 0) == [0])
        #expect(StripLivePages.indices(count: 0, active: 0).isEmpty)
    }

    /// While the strip moves both pages it is between are live, and a tapped chip's page too.
    @Test func livePagesFollowTheStripAndATappedTarget() {
        #expect(StripLivePages.indices(count: 6, active: 1, position: 2.4) == [0, 1, 2, 3])
        #expect(StripLivePages.indices(count: 6, active: 0, target: 4) == [0, 1, 4])
        #expect(StripLivePages.indices(count: 6, active: 0, position: -0.3) == [0, 1])
        #expect(StripLivePages.indices(count: 3, active: 2, position: .nan) == [1, 2])
    }

    /// A tab that was a live page when the swipe began lands with nothing to build.
    @Test func aLandingSaysWhetherItsPageWasLiveBeforeTheSwipe() {
        var log = StripLandingLog()
        log.mounted("a")
        log.mounted("b")
        log.swipeBegan()
        log.released(at: 1.0)
        log.landed(id: "b", at: 1.4)
        log.swipeBegan()
        log.released(at: 2.0)
        log.mounted("c")
        log.landed(id: "c", at: 2.5)
        #expect(log.landings.map(\.id) == ["b", "c"])
        #expect(log.landings.map(\.liveBeforeSwipe) == [true, false])
        #expect(abs((log.landings[0].usableMs ?? 0) - 400) < 0.001)
    }

    /// New Tab with its own page is usable at the landing; without one, only once the tab it made opens.
    @Test func newTabIsUsableAtTheLandingOnlyWithItsOwnPage() {
        var warm = StripLandingLog()
        warm.mounted(StripLandingLog.newTabKey)
        warm.released(at: 1.0)
        warm.landedOnNewTab(at: 1.5)
        #expect(warm.landings == [.init(id: StripLandingLog.newTabKey, liveBeforeSwipe: true, newTab: true, usableMs: 500)])

        var cold = StripLandingLog()
        cold.released(at: 1.0)
        cold.landedOnNewTab(at: 1.4)
        #expect(cold.landings.isEmpty)
        cold.newTabOpened(id: "t-new", at: 2.2)
        #expect(cold.landings.count == 1)
        #expect(cold.landings[0].liveBeforeSwipe == false)
        #expect(abs((cold.landings[0].usableMs ?? 0) - 1200) < 0.001)
        // Only once.
        cold.newTabOpened(id: "t-other", at: 3)
        #expect(cold.landings.count == 1)
        #expect(cold.json.contains("\"landings\""))
    }
}

struct TabsKitDevSwitchTests {
    @Test func onUnlessOff() {
        #expect(TabsKitDevSwitch.isOn(""))
        #expect(TabsKitDevSwitch.isOn("on"))
        #expect(!TabsKitDevSwitch.isOn("off"))
        #expect(TabsKitDevSwitch.liveNeighborsKey == "devswitch.tabs.liveNeighbors")
        #expect(TabsKitDevSwitch.newTabWarmKey == "devswitch.tabs.newTabWarm")
    }
}
