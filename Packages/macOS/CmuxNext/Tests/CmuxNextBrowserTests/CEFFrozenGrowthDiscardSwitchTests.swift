import Foundation
import Testing
@testable import CmuxNextBrowser

/// Nightly 2026-12-02: Chromium's freezing policy discarded hidden chat pages that cmux had frozen and kept pushing
/// their chat into (`tab_stats.discards_frozen` 12), on whole minutes after the engine started. Each read as "the
/// Chromium browser ended" and reopened in WebKit, blank until shown. The browser process starts with that discard off.
@Suite struct CEFFrozenGrowthDiscardSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func theBrowserProcessStartsWithFrozenGrowthDiscardOff(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 39, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains("disable-features=DiscardFrozenBrowsingInstancesWithGrowingPMF"))
    }

    @Test func noSwitchTurnsFrozenGrowthDiscardBackOn() {
        let switches = CEFSwitches.current(forkAPIVersion: 39, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(!switches.arguments.contains { $0.hasPrefix("enable-features=") && $0.contains("DiscardFrozenBrowsingInstancesWithGrowingPMF") })
    }
}
