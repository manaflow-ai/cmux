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
///
/// The list runs on a held clock and counts on a probe of its own: every kit suite runs in this
/// process at once, and the app's clock (`SurfaceMinuteClock.workspaces`, held by any other
/// list on screen) and the shared probe (counting every other list, reset by other tests) made
/// this test read other tests' lists under CI load (2026-12-15).
@MainActor
@Suite(.serialized) struct WorkspacesMinuteTickTests {
    /// Waits for `done` (true), or gives up after a generous deadline (false): what the list does
    /// on appear, disappear and a tick lands within run loop turns, however busy the main thread is.
    private func until(_ done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(20)
        while !done() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// How many times the page and its rows were rebuilt.
    private func redrawn(_ counts: [String: Int]) -> Int {
        (counts["ws.list.body"] ?? 0) + (counts["ws.row.body"] ?? 0)
    }

    private static func list(_ store: AppStore, _ creator: WorkspaceCreator, clock: SurfaceMinuteClock,
                             probe: ListApplyProbe) -> WorkspacesList {
        var list = WorkspacesList(store: store, creator: creator, open: { _ in })
        list.ownMinuteClock = clock
        list.ownProbe = probe
        return list
    }

    @Test func aMinuteTickRebuildsNoRowOfAListInATabThatIsNotSelected() async throws {
        var minute = MinuteClock.mark(Date())
        let clock = MinuteClock(now: minute, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        let probe = ListApplyProbe()
        probe.counting = true
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let root = Self.list(store, creator, clock: surface, probe: probe)
        let list = UIHostingController(rootView: NavigationStack { root })
        let tabs = UITabBarController()
        tabs.viewControllers = [list, UIViewController()]
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = tabs
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func tick() {
            minute.addTimeInterval(60)
            clock.tick(at: minute)
        }
        #expect(await until { surface.isShowing }, "the list on screen holds its clock")

        // Showing: the list's times follow the tick (the page reads the clock for its filter and
        // subtitle, a row for its time).
        _ = probe.takeCounts()
        tick()
        #expect(await until { redrawn(probe.counts) > 0 }, "a list on screen did not follow the minute: \(probe.counts)")

        // Another tab is selected: the list is alive and off screen, and a tick rebuilds nothing of it.
        tabs.selectedIndex = 1
        #expect(await until { !surface.isShowing }, "a list in a tab that is not selected still holds its clock")
        let left = surface.now
        _ = probe.takeCounts()
        tick()
        tick()
        // Nothing to wait for: a rebuild the ticks caused would run within these turns. The probe
        // is this list's alone, so nothing else counts here however long the turns take.
        try await Task.sleep(for: .milliseconds(200))
        let hidden = probe.takeCounts()
        #expect(surface.now == left, "a list in a tab that is not selected followed the minute")
        #expect(redrawn(hidden) == 0, "a minute tick rebuilt a list nobody sees: \(hidden)")
        #expect((hidden["ws.rows.body"] ?? 0) == 0, "a minute tick rebuilt rows nobody sees: \(hidden)")

        // Selected again: the times are the clock's at once.
        tabs.selectedIndex = 0
        #expect(await until { surface.isShowing })
        #expect(surface.now == minute, "the list came back with the times it left with")
        #expect(await until { redrawn(probe.counts) > 0 }, "the list did not catch up on return: \(probe.counts)")
    }
}
#endif
