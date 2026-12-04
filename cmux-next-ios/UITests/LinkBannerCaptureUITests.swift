import XCTest

/// The Workspaces connection banner through a link's life, light and dark, from the DEBUG
/// `-cmux-mobile-demo link-*` demos (DemoDriver+LinkBanner.swift), which put each phase through the
/// live coordinator's own rule. Frames are seconds after launch; the demo starts its link 1.2 s in.
/// - cold launch: the first dial links in 2 s; nothing shows.
/// - blip: a 3 s drop; nothing shows during or after.
/// - outage: a 15 s drop; nothing at 5 s, "Reconnecting…" from 10 s, gone once linked at 15 s.
/// - first dial slow: a first dial past the bound says "Connecting…".
/// - Mac offline: "Offline" at once, as before.
final class LinkBannerCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    func testLinkBannerStates() {
        let g = "Link banner"
        let tab = ["-cmux-mobile-tab", "workspaces"]
        capture([
            Scene(group: g, id: "cold-launch", args: tab + ["-cmux-mobile-demo", "link-cold-launch"], settle: 0,
                  frames: [("cold-launch-dialing-1s", 2.2), ("cold-launch-linked", 5.0)]),
            Scene(group: g, id: "blip", args: tab + ["-cmux-mobile-demo", "link-blip"], settle: 0,
                  frames: [("blip-down-2s", 3.2), ("blip-back", 6.0)]),
            Scene(group: g, id: "outage", args: tab + ["-cmux-mobile-demo", "link-outage"], settle: 0,
                  frames: [("outage-5s-nothing", 6.2), ("outage-12s-reconnecting", 13.2), ("outage-back", 18.0)]),
            Scene(group: g, id: "first-dial-slow", args: tab + ["-cmux-mobile-demo", "link-first-dial-slow"], settle: 0,
                  frames: [("first-dial-5s-nothing", 6.2), ("first-dial-12s-connecting", 13.2)]),
            Scene(group: g, id: "mac-offline", args: tab + ["-cmux-mobile-demo", "link-mac-offline"], settle: 0,
                  frames: [("mac-offline", 3.5)]),
        ])
    }

    /// The same, asserted: the banner's text at each moment (what the frames show).
    @MainActor
    func testLinkBannerTimeline() {
        func launch(_ demo: String) -> XCUIApplication {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-demo", demo]
            app.launch()
            return app
        }
        func banner(_ app: XCUIApplication, _ text: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
        }

        var app = launch("link-blip")
        C.pause(3.2)
        XCTAssertFalse(banner(app, "Reconnecting…").exists, "a 3 s blip shows no banner")
        C.pause(2.5)
        XCTAssertFalse(banner(app, "Connected").exists, "a return flashes no Connected")
        app.terminate()

        app = launch("link-outage")
        C.pause(6.2)
        XCTAssertFalse(banner(app, "Reconnecting…").exists, "5 s into an outage: nothing yet")
        XCTAssertTrue(banner(app, "Reconnecting…").waitForExistence(timeout: 8), "past 10 s: Reconnecting…")
        C.pause(6)
        XCTAssertFalse(banner(app, "Reconnecting…").exists, "linked again: the banner is gone")
        XCTAssertFalse(banner(app, "Connected").exists, "and no Connected in its place")
        app.terminate()

        app = launch("link-first-dial-slow")
        XCTAssertTrue(banner(app, "Connecting…").waitForExistence(timeout: 16), "a slow first dial says Connecting…")
        XCTAssertFalse(banner(app, "Reconnecting…").exists)
        app.terminate()
    }
}
