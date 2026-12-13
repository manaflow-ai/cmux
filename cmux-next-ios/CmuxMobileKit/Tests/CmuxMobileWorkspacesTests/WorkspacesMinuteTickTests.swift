#if os(iOS)
import CmuxMobileDesign
@testable import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list rebuilds its rows on a minute tick only while it shows. In a tab that was
/// not selected it rebuilt them on every minute mark, inside a frame of what was on screen: one
/// late frame a minute under a Chief conversation (17 to 19 ms of main thread on the iOS 27.2
/// simulator, 2026-12-12).
@MainActor
@Suite(.serialized) struct WorkspacesMinuteTickTests {
    private func settle(_ turns: Int = 5) {
        for _ in 0..<turns { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
    }

    /// How many times the page and its rows were rebuilt.
    private func redrawn(_ counts: [String: Int]) -> Int {
        (counts["ws.list.body"] ?? 0) + (counts["ws.row.body"] ?? 0)
    }

    /// It reads three things the whole process shares (`SurfaceMinuteClock.workspaces`, `MinuteClock.shared` and
    /// `ListApplyProbe.shared`'s counts) across run-loop turns, so it runs alone (`CMUX_KIT_MEASURED_ALONE=1`,
    /// scripts/ci/ios_kit_measured_alone.py): in the main pass another suite's Workspaces list, drawn in those turns,
    /// held the clock and was counted ("a list in a tab that is not selected still holds its clock", "ws.list.body":
    /// 2 for a list nobody sees; kit runs 49111097256 and 49112511159, ios-kit step 82f6d855d4fb, 2026-12-13).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "reads the process's one Workspaces clock and draw counts: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func aMinuteTickRebuildsNoRowOfAListInATabThatIsNotSelected() throws {
        SurfaceMinuteClock.workspaces.hideAll()
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let list = UIHostingController(rootView: NavigationStack { WorkspacesList(store: store, creator: creator, open: { _ in }) })
        let tabs = UITabBarController()
        tabs.viewControllers = [list, UIViewController()]
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = tabs
        window.makeKeyAndVisible()
        let probe = ListApplyProbe.shared
        probe.counting = true
        var minute = Date()
        defer {
            window.isHidden = true
            probe.counting = false
            _ = probe.takeCounts()
            SurfaceMinuteClock.workspaces.hideAll()
            MinuteClock.shared.tick(at: Date())
        }
        func tick() {
            minute.addTimeInterval(60)
            MinuteClock.shared.tick(at: minute)
            settle()
        }
        settle()
        #expect(SurfaceMinuteClock.workspaces.isShowing, "the list on screen holds its clock")

        // Showing: the list's times follow the tick (the page reads the clock for its filter and
        // subtitle, a row for its time).
        _ = probe.takeCounts()
        tick()
        let shown = probe.takeCounts()
        #expect(redrawn(shown) > 0, "a list on screen did not follow the minute: \(shown)")

        // Another tab is selected: the list is alive and off screen, and a tick rebuilds nothing of it.
        tabs.selectedIndex = 1
        settle()
        #expect(!SurfaceMinuteClock.workspaces.isShowing, "a list in a tab that is not selected still holds its clock")
        _ = probe.takeCounts()
        tick()
        tick()
        let hidden = probe.takeCounts()
        #expect(redrawn(hidden) == 0, "a minute tick rebuilt a list nobody sees: \(hidden)")
        #expect((hidden["ws.rows.body"] ?? 0) == 0, "a minute tick rebuilt rows nobody sees: \(hidden)")

        // Selected again: the times are the clock's at once.
        tabs.selectedIndex = 0
        settle()
        #expect(SurfaceMinuteClock.workspaces.isShowing)
        #expect(SurfaceMinuteClock.workspaces.now == minute, "the list came back with the times it left with")
        let back = probe.takeCounts()
        #expect(redrawn(back) > 0, "the list did not catch up on return: \(back)")
    }
}
#endif
