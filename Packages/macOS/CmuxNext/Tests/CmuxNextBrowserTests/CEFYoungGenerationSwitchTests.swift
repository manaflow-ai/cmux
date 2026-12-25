import Foundation
import Testing
@testable import CmuxNextBrowser

/// A long chat's renderer scavenged its young generation far more often than a short chat's while streaming
/// (CEFSwitches.youngGeneration), so renderers start with a 32 MB semi-space. Chromium's own spare renderer and
/// idle background services are off; component updates stay on (CRLSet, CT log list).
@Suite struct CEFYoungGenerationSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.debug.tag"])
    func renderersStartWithALargerYoungGeneration(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 7, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains("js-flags=--min-semi-space-size=32"))
    }

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func chromiumBuiltInSpareRendererAndIdleServicesAreOff(bundle: String) {
        let args = CEFSwitches.current(forkAPIVersion: 30, bundleIdentifier: bundle, environment: [:]).arguments
        let disabledFeatures = Set(
            args.filter { $0.hasPrefix("disable-features=") }
                .flatMap { $0.dropFirst("disable-features=".count).split(separator: ",").map(String.init) }
        )
        #expect(disabledFeatures.contains("SpareRendererForSitePerProcess"))
        for feature in [
            "OptimizationHints",
            "OptimizationGuideModelDownloading",
            "OptimizationGuideOnDeviceModel",
            "MediaRouter",
            "DialMediaRouteProvider",
            "AutofillServerCommunication",
            "InterestFeedContentSuggestions",
            "LiveCaption",
            "GlobalMediaControls",
            "HardwareMediaKeyHandling",
            "BackgroundTracing",
        ] {
            #expect(disabledFeatures.contains(feature), "missing disabled feature: \(feature)")
        }
        for flag in [
            "disable-domain-reliability",
            "disable-sync",
            "disable-default-apps",
            "no-pings",
            "metrics-recording-only",
        ] {
            #expect(args.contains(flag), "missing idle switch: \(flag)")
        }
    }

    /// Component updates deliver the CRLSet and the Certificate Transparency log list; Chromium stops enforcing
    /// CT once that list is 10 weeks old (docs/security/chrome-parity.md).
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func componentUpdatesStayOn(bundle: String) {
        let args = CEFSwitches.current(forkAPIVersion: 30, bundleIdentifier: bundle, environment: [:]).arguments
        #expect(!args.contains { CEFSwitches.normalizedSwitchName($0) == "disable-component-update" })
    }
}
