import Foundation
import Testing
@testable import CmuxNextBrowser

/// cmux20-bench idle trace, 2026-12-02: Chromium's CpuHealthTracker (a system CPU probe every 15 s and the per-tab
/// CPU queries it starts) and PageResourceMonitor (a CPU and memory query of every page every 2 min, for UMA) woke the
/// app's main thread, Chromium's UI thread, about 0.3 times a second at idle. cmux shows no performance intervention
/// UI and uploads no UMA; the fork's `cmux-no-performance-detection` (cef#80) runs neither. Older forks ignore it.
@Suite struct CEFPerformanceDetectionSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func theBrowserProcessStartsWithNoPerformanceDetection(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 39, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains("cmux-no-performance-detection"))
    }
}
