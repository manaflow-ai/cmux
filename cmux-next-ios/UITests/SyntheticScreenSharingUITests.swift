import XCTest

/// Leo, 2026-11-27: "these feel extremely mockable to be de facto enough".
///
/// The presentation half of the synthetic screen-share detector, in the app's real window scene:
/// `SyntheticScreenShareProbe` (CMUX_SCREEN_SHARE_SYNTHETIC=1) feeds synthetic host H.264 through
/// the production sink, decoder and display renderer, and requires each frame's grey in the
/// renderer's displayed pixels, p95 under 250 ms, at 320x240 and 1280x720.
final class SyntheticScreenSharingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testHostFramesReachTheViewerWithinBudget() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_SCREEN_SHARE_SYNTHETIC"] = "1"
        app.launch()
        defer { app.terminate() }
        let summary = app.descendants(matching: .any)["debug.screenShareSyntheticSummary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 90), "the synthetic screen-share probe published a verdict")
        let line = summary.label
        let attachment = XCTAttachment(string: line)
        attachment.name = "SCREEN_SHARE_SYNTHETIC"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(line.hasPrefix("PASS "), line)
    }
}
