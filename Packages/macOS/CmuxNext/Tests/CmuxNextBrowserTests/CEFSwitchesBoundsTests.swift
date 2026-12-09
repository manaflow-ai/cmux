@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor @Suite struct CEFSwitchesBoundsTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func cefSwitchesDisablePrerender2AndBoundBackForwardCache(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains(CEFSwitches.prerender2Off))
        #expect(switches.arguments.contains(CEFSwitches.backForwardCacheBounded))
    }

    @Test func rendererReportEncodesDiagnosticParityKeys() throws {
        let report = CEFRendererReport(
            intervalMs: 0, pages: [], helpers: [],
            shimLiveBrowsers: 3, tabsByBrowser: 2, unplacedOrphans: 1, hasSparePage: true
        )
        let data = try CEFRendererReport.encoded(report)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["shim_live_browsers"] as? Int == 3)
        #expect(object["tabs_by_browser"] as? Int == 2)
        #expect(object["unplaced_orphans"] as? Int == 1)
        #expect(object["has_spare_page"] as? Bool == true)
    }
}
