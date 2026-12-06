import Foundation
import Testing
@testable import CmuxNextBrowser

/// Chrome's Variations seed fetch never runs in cmux's browser. CVE-2026-134401 (Critical, Chrome
/// 158.0.8127.88, crbug 554051967) is in that fetch: `VariationsService` retries a failed HTTPS
/// fetch over plain HTTP (fixed upstream by "Disable VariationsService HTTP fallback by default",
/// Chromium change 8845201). The pinned fork (Chromium 157.0.8103.66) predates the fix. An unbranded
/// build like ours fetches only when a Variations server URL is on its command line
/// (`IsFetchingEnabled` in components/variations/service/variations_service.cc), so no launch of
/// cmux may pass one, a development build's extra switches included.
@Suite struct CEFVariationsSeedFetchTests {
    static let fetchSwitches = [
        "variations-server-url",
        "variations-insecure-server-url",
        "accept-empty-variations-seed-signature",
    ]

    private static func normalized(_ entry: String) -> String {
        String(entry.drop { $0 == "-" }.prefix { $0 != "=" }).lowercased()
    }

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func noLaunchNamesAVariationsServer(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.arguments.contains { Self.fetchSwitches.contains(Self.normalized($0)) })
    }

    @Test func aDevelopmentBuildsExtraSwitchesCannotTurnTheFetchOn() {
        let environment = ["CMUX_NEXT_CEF_EXTRA_SWITCHES":
            "--variations-server-url=https%3A%2F%2Fseed.example:VARIATIONS-INSECURE-SERVER-URL=x:--Accept-Empty-Variations-Seed-Signature:enable-logging"]
        let switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: "com.cmuxterm.app.debug.tag",
                                           environment: environment)
        let names = switches.arguments.map(Self.normalized)
        #expect(names.contains("enable-logging"), "other development switches still pass")
        #expect(!names.contains { Self.fetchSwitches.contains($0) })
    }

    @Test func directExtraSwitchesCannotBypassFilterWithCaseOrLeadingDashes() {
        let switches = CEFSwitches(
            forkAPIVersion: 40,
            useMockKeychain: true,
            loadExtensions: [],
            extraSwitches: [
                "--variations-server-url=https://seed.example",
                "-Variations-Insecure-Server-Url=http://seed.example",
                "VARIATIONS-SERVER-URL=https://seed.example",
                "--ACCEPT-EMPTY-VARIATIONS-SEED-SIGNATURE",
                "enable-logging",
            ]
        )
        let names = switches.arguments.map(Self.normalized)
        #expect(names.contains("enable-logging"))
        #expect(!names.contains { Self.fetchSwitches.contains($0) })
    }
}
