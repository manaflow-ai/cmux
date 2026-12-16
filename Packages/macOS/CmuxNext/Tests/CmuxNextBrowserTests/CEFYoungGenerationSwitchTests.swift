import Foundation
import Testing
@testable import CmuxNextBrowser

/// Global `js-flags=--min-semi-space-size=32` forced a 64 MB V8 young generation in every renderer
/// (uBlock, spares, Home, and idle web tabs). Renderers instead grow from V8's default, Chromium's
/// redundant built-in spare renderer is disabled (`SpareRendererForSitePerProcess`), and idle
/// background disk writers are turned off.
@Suite struct CEFYoungGenerationSwitchTests {
    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func renderersDoNotForceGlobalLargeYoungGeneration(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 7, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.arguments.contains { $0.contains("min-semi-space-size") })
    }

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func chromiumBuiltInSpareRendererAndIdleDiskWritersAreOff(bundle: String) {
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
            "BackgroundTracing",
        ] {
            #expect(disabledFeatures.contains(feature), "missing disabled feature: \(feature)")
        }
        for flag in [
            "disable-component-update",
            "disable-domain-reliability",
            "disable-sync",
            "disable-default-apps",
            "no-pings",
            "metrics-recording-only",
        ] {
            #expect(args.contains(flag), "missing idle disk-write switch: \(flag)")
        }
    }
}
