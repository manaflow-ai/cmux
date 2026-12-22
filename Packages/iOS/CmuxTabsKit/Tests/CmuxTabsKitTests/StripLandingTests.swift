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

    /// Right after a page opens no page beside it is mounted; the next tab comes first, then the
    /// previous one. A page the strip moves toward, or a tapped chip's, mounts whatever `sides` says.
    @Test func sidePagesWaitForTheOpenToSettle() {
        #expect(StripLivePages.indices(count: 6, active: 2, sides: 0) == [2])
        #expect(StripLivePages.indices(count: 6, active: 2, sides: 1) == [2, 3])
        #expect(StripLivePages.indices(count: 6, active: 2, sides: 2) == [1, 2, 3])
        #expect(StripLivePages.indices(count: 6, active: 2, position: 2.2, sides: 0) == [2, 3])
        #expect(StripLivePages.indices(count: 6, active: 2, position: 1.7, sides: 0) == [1, 2])
        #expect(StripLivePages.indices(count: 6, active: 2, target: 5, sides: 0) == [2, 5])
    }

    /// The wake raises the sides 0, 1, 2 after the delay and the spacing; a cancel stops it where it is.
    @MainActor @Test func theWakeMountsOneSideAtATime() async {
        var steps: [Int] = []
        var slept: [Duration] = []
        await StripNeighbourWake.run({ steps.append($0) }, sleep: { slept.append($0) })
        #expect(steps == [0, 1, 2])
        #expect(slept == [StripNeighbourWake.delay, StripNeighbourWake.spacing])
        #expect(StripNeighbourWake.delay >= .milliseconds(400), "past the push and the open's first settle")

        var cancelled: [Int] = []
        await StripNeighbourWake.run({ cancelled.append($0) }, sleep: { _ in throw CancellationError() })
        #expect(cancelled == [0])
    }

    /// A page beside the active one is off screen on the resting page only with `tabs.hiddenPause`;
    /// while the page zooms or the grid shows it always is (the row is not drawn), and never while
    /// the row moves.
    @Test func aNeighbourIsOffScreenThroughTheZoom() {
        let phases: [TabZoomState.Phase] = [.page, .interactive, .animating, .overview]
        for phase in phases {
            #expect(NeighbourPageVisibility.isOffScreen(phase: phase, pausesHiddenPages: false, rowMoving: false) == (phase != .page),
                    "\(phase)")
            #expect(NeighbourPageVisibility.isOffScreen(phase: phase, pausesHiddenPages: true, rowMoving: false), "\(phase)")
            for pauses in [false, true] {
                #expect(!NeighbourPageVisibility.isOffScreen(phase: phase, pausesHiddenPages: pauses, rowMoving: true), "\(phase)")
            }
        }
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

    /// The New Tab chip's menu keeps the tab on screen: the landing is live when that tab's page
    /// was live as the swipe began, and usable once the menu shows. With no menu, the landing waits
    /// for the tab the chip made.
    @Test func theNewTabMenuKeepsTheTabOnScreen() {
        var menu = StripLandingLog()
        menu.mounted("t-last")
        menu.swipeBegan()
        menu.released(at: 1.0)
        menu.newTabMenuShown(keeping: "t-last", at: 1.5)
        #expect(menu.landings == [.init(id: StripLandingLog.newTabKey, liveBeforeSwipe: true, newTab: true, usableMs: 500)])

        // A tab that was only built for the landing does not count.
        var built = StripLandingLog()
        built.swipeBegan()
        built.mounted("t-last")
        built.released(at: 1.0)
        built.newTabMenuShown(keeping: "t-last", at: 1.5)
        #expect(built.landings.first?.liveBeforeSwipe == false)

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
        #expect(TabsKitDevSwitch.newTabMenuKey == "devswitch.tabs.newTabMenu")
    }
}

/// A tab opened on the device before its backend made it keeps its views when the backend's tab
/// takes over (`TabsKitTab.viewID`): the chip, the page and the row keep one identity (the strip's
/// `StripEntry.viewID` is the tab's).
struct TabViewIdentityTests {
    @Test func viewIDFollowsTheTabThatTookOver() {
        let local = TabsKitTab(id: "pending-1", kind: .terminal, title: "Terminal", address: .placeholder("x"))
        #expect(local.viewID == "pending-1")
        let real = TabsKitTab(id: "t-9", kind: .terminal, title: "zsh", address: .placeholder("x"), viewID: "pending-1")
        #expect(real.id == "t-9")
        #expect(real.viewID == local.viewID)
    }

    @Test func aPickIsTimedToItsTabAndItsBind() {
        var log = StripLandingLog()
        log.mounted("t-last", at: 0.5)
        log.newTabPicked("terminal", from: "t-last", at: 1.0)
        log.mounted("pending-1", at: 1.02)
        log.activated("pending-1", viewID: "pending-1", at: 1.05)
        log.activated("t-9", viewID: "pending-1", at: 4.0)
        let pick = log.picks[0]
        #expect(pick.opened == "pending-1")
        // Mounted before it was active: its page was up when it became active.
        #expect(abs((pick.mountedMs ?? 0) - 50) < 0.001)
        #expect(abs((pick.activeMs ?? 0) - 50) < 0.001)
        #expect(pick.bound == "t-9")
        #expect(abs((pick.boundMs ?? 0) - 3000) < 0.001)
        #expect(!pick.pageRebuilt)
        // A page rebuilt after it opened is caught.
        log.unmounted("pending-1")
        #expect(log.picks[0].pageRebuilt)
        #expect(log.json.contains("\"picks\""))
    }
}
