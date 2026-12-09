@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// Verifies that unplaced Chromium orphan browsers are reaped after `CEFOrphanTabs.unplacedTTL`
    /// (10 s) via the injectable `now` clock seam instead of leaking renderer processes indefinitely.
    @MainActor @Suite(.serialized) struct CEFOrphanTabsReapTests {
        @Test func unplacedOrphanReapsAfterTTLViaClockSeam() throws {
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            var fakeNow = ContinuousClock.now
            runtime.orphans.now = { fakeNow }

            // Adopt an orphan browser in an unknown window under forkAPI >= 8 -> tracked as unplaced.
            let orphanBrowser: Int32 = 901
            runtime.orphans.adopt(browser: orphanBrowser, window: 777, created: .none)
            #expect(runtime.orphans.unplaced[orphanBrowser] != nil)
            #expect(!SpareSpy.closed.contains(orphanBrowser))

            // Before 10s TTL: must NOT reap.
            fakeNow = fakeNow.advanced(by: .seconds(9))
            runtime.orphans.reapExpiredUnplaced()
            #expect(runtime.orphans.unplaced[orphanBrowser] != nil)
            #expect(!SpareSpy.closed.contains(orphanBrowser))

            // At 10s TTL: must close the orphan browser via shim and remove it from `unplaced`.
            fakeNow = fakeNow.advanced(by: .seconds(1))
            runtime.orphans.reapExpiredUnplaced()
            #expect(runtime.orphans.unplaced[orphanBrowser] == nil)
            #expect(SpareSpy.closed.contains(orphanBrowser))
        }
    }
}
