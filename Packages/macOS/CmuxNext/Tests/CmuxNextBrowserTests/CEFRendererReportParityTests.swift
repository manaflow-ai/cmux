@testable import CmuxNextBrowser
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

extension CEFSparePageSuites {
    /// Verifies `CEFRendererReport.withParity` reads live browser parity counters from the runtime
    /// and its shim (`shimLiveBrowsers`, `tabsByBrowser`, `unplacedOrphans`, `hasSparePage`) and
    /// encodes them as snake_case JSON fields.
    @MainActor @Suite(.serialized) struct CEFRendererReportParityTests {
        @Test func withParityReadsRuntimeAndShimCountersAndEncodesSnakeCase() throws {
            let clock = ManualClock()
            let (runtime, root) = try CEFSparePageTests.runtime(forkAPI: 27, clock: clock)
            defer { CEFSparePageTests.tearDown(runtime, root) }

            _ = try CEFSparePageTests.liveHost(runtime)
            _ = try CEFSparePageTests.spareWithPage(runtime)
            runtime.orphans.adopt(browser: 911, window: 777, created: .none)
            SpareSpy.liveBrowsers = 4

            let report = CEFRendererReport.withParity(intervalMs: 0, pages: [], helpers: [], runtime: runtime)
            #expect(report.shimLiveBrowsers == 4)
            // liveHost's tab (10) + spareWindow's placeholder (20) are registered in tabsByBrowser.
            #expect(report.tabsByBrowser == runtime.tabsByBrowser.count)
            #expect(report.tabsByBrowser == 2)
            #expect(report.unplacedOrphans == 1)
            #expect(report.hasSparePage == true)

            let data = try CEFRendererReport.encoded(report)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["shim_live_browsers"] as? Int == 4)
            #expect(object["tabs_by_browser"] as? Int == 2)
            #expect(object["unplaced_orphans"] as? Int == 1)
            #expect(object["has_spare_page"] as? Bool == true)
        }
    }
}
