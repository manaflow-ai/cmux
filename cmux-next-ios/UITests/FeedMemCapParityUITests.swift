import XCTest

/// MEM-CAP stills for the UX parity gate (`scripts/ci/ios_ux_parity.py`, `cmux-next-ios-sim.sh ux-parity`): a Feed of
/// 3,000 plain events with no live traffic, driven by the app's return probe in its stills mode
/// (`CMUX_MOBILE_FEED_RETURN_PROBE_SHOTS=1`, `FeedReturnProbe.shotRun`): the top, deep at `stress-1500`, back by
/// the status bar, back by the pill's action, `.finished` at the top and at its end, `.errors` ("No matching
/// events") and all again. The probe writes `MEMCAP-SHOT NAME` and rests; this test captures the screen then, as
/// `uistate~~feed-memcap-parity~~NAME~~LOOK`, in light and dark. Scratch rig (not for merge).
final class FeedMemCapParityUITests: UIStateCaptureCase {
    static let group = "feed-memcap-parity"
    static let states = ["top", "deep", "status-bar-return", "pill-return", "filter-finished-top",
                         "filter-finished-end", "filter-errors", "all-again"]

    @MainActor
    func testFeedMemCapParityStills() {
        for look in Look.allCases {
            let nonce = UUID().uuidString
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "3000"
            app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_PLAIN"] = "1"
            app.launchEnvironment["CMUX_MOBILE_FEED_RETURN_PROBE"] = nonce
            app.launchEnvironment["CMUX_MOBILE_FEED_RETURN_PROBE_SHOTS"] = "1"
            app.launchArguments += ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.settings.appearance", look.rawValue]
            app.launch()
            var shot = Set<String>()
            var text = ""
            let t0 = Date()
            while Date().timeIntervalSince(t0) < 25 * 60 {
                text = FeedMemCapReturnUITests.probeText(nonce: nonce) ?? ""
                for line in text.split(separator: "\n") where line.hasPrefix("MEMCAP-SHOT ") {
                    let name = String(line.dropFirst("MEMCAP-SHOT ".count).split(separator: " ").first ?? "")
                    guard !name.isEmpty, !shot.contains(name) else { continue }
                    shot.insert(name)
                    Self.pause(1)
                    attachShot(group: Self.group, id: name, look: look, miss: nil)
                }
                if text.contains("MEMCAP-DONE") { break }
                if text.isEmpty, Date().timeIntervalSince(t0) < 120 { app.tapFirstRunSetupPage() }
                Self.pause(0.5)
            }
            for name in Self.states where !shot.contains(name) {
                attachShot(group: Self.group, id: name, look: look, miss: "the probe never reached it")
            }
            let lines = XCTAttachment(string: text.isEmpty ? "no probe output" : text)
            lines.name = "MEMCAP-\(look.rawValue)"
            lines.lifetime = .keepAlways
            add(lines)
            app.terminate()
        }
    }
}
