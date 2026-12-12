import Foundation
import Testing
@testable import CmuxNextBrowser

/// hang-watch 49e264bbc4: the app's main thread waited 2.2 s (5 ms of CPU) on an atomic add into a
/// histogram bucket, inside a Chromium pump pass. Chromium keeps histogram counts in a memory-mapped
/// file under the profile (PersistentHistograms, MappedFile storage), which only feeds UMA uploads
/// cmux does not send, so the browser process starts with the feature off and counts in its heap.
@Suite struct CEFPersistentHistogramsSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func theBrowserProcessStartsWithPersistentHistogramsOff(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 7, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains("disable-features=PersistentHistograms"))
    }

    @Test func noSwitchTurnsPersistentHistogramsBackOn() {
        let switches = CEFSwitches.current(forkAPIVersion: 37, bundleIdentifier: "com.cmuxterm.app.nightly", environment: [:])
        #expect(!switches.arguments.contains { $0.hasPrefix("enable-features=") && $0.contains("PersistentHistograms") })
    }
}
