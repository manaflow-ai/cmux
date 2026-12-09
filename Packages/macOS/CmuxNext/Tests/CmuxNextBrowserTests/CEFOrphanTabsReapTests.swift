import AppKit
@testable import CmuxNextBrowser
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

extension CEFSparePageSuites {
    /// Verifies unplaced Chromium orphan reaping driven by the real `DemandTimer` on `runtime.clock`,
    /// plus `adoptPopupWindow`, `placeUnplaced`, and shutdown reaper cancellation/guards.
    @MainActor @Suite(.serialized) struct CEFOrphanTabsReapTests {
        private static func waitUntil(_ condition: () -> Bool) async -> Bool {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition() {
                guard ContinuousClock.now < limit else { return false }
                await Task.yield()
            }
            return true
        }

        @Test func unplacedOrphanReapsViaRealTimerOnInjectedClock() async throws {
            let clock = ManualClock()
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27, clock: clock)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            let orphanBrowser: Int32 = 901
            runtime.orphans.adopt(browser: orphanBrowser, window: 777, created: .none)
            #expect(runtime.orphans.unplaced[orphanBrowser] != nil)
            try await clock.waitForSleeper()

            // Before 10s TTL: timer has not fired, orphan remains unclosed.
            clock.advance(by: .seconds(9))
            for _ in 0..<10 { await Task.yield() }
            #expect(runtime.orphans.unplaced[orphanBrowser] != nil)
            #expect(!SpareSpy.closed.contains(orphanBrowser))

            // At 10s TTL: real DemandTimer fires on runtime.clock and closes the orphan.
            clock.advance(by: .seconds(1))
            let reaped = await Self.waitUntil { SpareSpy.closed.contains(orphanBrowser) }
            #expect(reaped, "unplacedReaper timer should close expired orphan at 10s TTL")
            #expect(runtime.orphans.unplaced[orphanBrowser] == nil)
        }

        @Test func adoptPopupWindowClearsUnplacedReaperAndEarlyEvents() async throws {
            _ = NSApplication.shared
            let clock = ManualClock()
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27, clock: clock)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            let (host, _, _) = try CEFSparePageTests.liveHost(runtime)
            runtime.hosts[host.key] = host
            defer { runtime.hosts[host.key] = nil }
            runtime.lastShownWebHost = host

            let popupBrowser: Int32 = 902
            runtime.orphans.adopt(browser: popupBrowser, window: 888, created: .none)
            #expect(runtime.orphans.keepEarly(.title(browser: popupBrowser, title: "Popup"), browser: popupBrowser))
            try await clock.waitForSleeper()

            // Popup adoption clears unplaced, its reaper deadline, and earlyEvents.
            runtime.popupWindowCreated(window: 888, browser: popupBrowser)
            let adopted = await Self.waitUntil { runtime.tabsByBrowser[popupBrowser] != nil }
            #expect(adopted)
            let popupTab = try #require(runtime.tabsByBrowser[popupBrowser])
            #expect(runtime.orphans.unplaced[popupBrowser] == nil)
            #expect(runtime.orphans.takeEarlyEvents(popupBrowser).isEmpty)

            // Attach the popup window so `CEFPaneHost.popupAttachDeadline` cancels too, proving
            // `unplacedReaper` itself was cancelled and zero sleepers remain on `clock`.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = popupTab.host.hostView
            #expect(popupTab.host.attachPopupWindowIfNeeded(popupTab))
            #expect(await Self.waitUntil { clock.sleeperCount == 0 }, "both unplacedReaper and popupAttachDeadline must be cancelled")

            // Advancing well past the 10s TTL must not close the adopted popup browser.
            clock.advance(by: .seconds(15))
            for _ in 0..<20 { await Task.yield() }
            #expect(!SpareSpy.closed.contains(popupBrowser))
        }

        @Test func placeUnplacedClearsReaperAndPreservesEarlyEvents() async throws {
            let clock = ManualClock()
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27, clock: clock)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            let (host, _, _) = try CEFSparePageTests.liveHost(runtime)
            runtime.hosts[host.key] = host
            defer { runtime.hosts[host.key] = nil }

            let orphanBrowser: Int32 = 903
            runtime.orphans.adopt(browser: orphanBrowser, window: 777, created: .none)
            #expect(runtime.orphans.keepEarly(.title(browser: orphanBrowser, title: "Early Title"), browser: orphanBrowser))
            try await clock.waitForSleeper()

            // Fork inserts orphan into live host window 1 -> dropUnplaced preserves earlyEvents for adoption.
            runtime.orphans.placeUnplaced(browser: orphanBrowser, window: 1)
            #expect(runtime.orphans.unplaced[orphanBrowser] == nil)
            #expect(await Self.waitUntil { clock.sleeperCount == 0 }, "placeUnplaced must cancel unplacedReaper")
            let adopted = await Self.waitUntil { runtime.tabsByBrowser[orphanBrowser] != nil }
            #expect(adopted)
            #expect(runtime.tabsByBrowser[orphanBrowser]?.state.title == "Early Title")

            // Advancing past TTL must never close the placed browser.
            clock.advance(by: .seconds(15))
            for _ in 0..<20 { await Task.yield() }
            #expect(!SpareSpy.closed.contains(orphanBrowser))
        }

        @Test func shutdownCancelsUnplacedReaperAndGuardsReap() async throws {
            let clock = ManualClock()
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27, clock: clock)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            let orphanBrowser: Int32 = 904
            runtime.orphans.adopt(browser: orphanBrowser, window: 777, created: .none)
            try await clock.waitForSleeper()

            // Shutdown cancels the reaper and marks runtime unable to accept new browsers.
            runtime.state = .shutDown
            runtime.orphans.cancelReaper()
            #expect(await Self.waitUntil { clock.sleeperCount == 0 }, "shutdown cancelReaper must cancel pending sleeper")

            clock.advance(by: .seconds(15))
            for _ in 0..<20 { await Task.yield() }
            runtime.orphans.reapExpiredUnplaced()
            #expect(!SpareSpy.closed.contains(orphanBrowser), "reaper must not close browsers after shutdown")
        }
    }
}
