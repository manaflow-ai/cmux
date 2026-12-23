import XCTest

/// The intro's screenshots (setup's first page: a strip of real cmux screens): the app's
/// own screens on mock data, in light and dark, attached as `uistate~~tour~~<page>~~<look>`.
/// The page's images are cropped from them (`OnboardingTour*` in CmuxMobileOnboarding's
/// asset catalog), so the intro shows what the person will get. The browser's page is
/// cmux.com, live (Aziz 2026-12-02: "use cmux.com for the browser website"). The terminal's
/// picture is not taken here: it is a real Codex session in a cmux NEXT Mac app, opened from a simulator
/// on the same Mac (2026-12-03, a tagged dev Mac build at feat-cmux-next 0fe6b5fc).
/// Its composer was then redrawn without the voice button, which Release builds hide (App Review,
/// 2026-12-05): the message field moved left into the button's place, nothing else changed. The agent
/// and chief pictures were retaken then too (`shots statusbar=clean agent=... chief=...`).
///
/// Every display the previews are drawn for has its own pictures (`IntroShotLayout`): run this suite on
/// each device, which captures every orientation the app turns to there. Give the simulator the clean 9:41 status bar first
/// (`simctl status_bar UDID override`, as `shots statusbar=clean` does; `test` has no such argument):
///
///     scripts/ios-live/ios-live test test ui=OnboardingTourShotsUITests device=ipad-13
///
/// (also `device=ipad-air-11`, `device=iPad-mini-A17-Pro`, `device=iPhone-SE-3rd-generation`; iPhone Duo folded, then
/// unfolded). `cmux-next-ios/scripts/onboarding-previews.py import EVIDENCE` writes the asset catalog from the
/// attachments, each named with the display's size in points: `uistate~~tour~~<page>-<W>x<H>~~<look>`.
final class OnboardingTourShotsUITests: UIStateCaptureCase {
    @MainActor
    func testTourScreens() {
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            for look in Look.allCases {
                for page in ["terminal", "agent", "chief", "browser"] {
                    device.appearance = look.device
                    device.orientation = orientation
                    let app = open(page, look: look)
                    defer { app.terminate() }
                    let window = app.windows.firstMatch.frame.size
                    // A phone's screen keeps the app upright: there is one picture, not two.
                    if orientation != .portrait, window.width <= window.height { return }
                    let miss = settle(page, app)
                    let id = "\(page)-\(Int(window.width))x\(Int(window.height))"
                    let shot = XCTAttachment(screenshot: Self.display(of: app))
                    shot.lifetime = .keepAlways
                    shot.name = (miss == nil ? "uistate" : "uimiss") + "~~tour~~\(id)~~\(look.rawValue)" + (miss.map { "~~\($0)" } ?? "")
                    add(shot)
                    if let miss { XCTFail("\(id), \(look.rawValue): \(miss)") }
                }
            }
        }
    }

    @MainActor
    private func open(_ page: String, look: Look) -> XCUIApplication {
        let app = XCUIApplication()
        let demo = ["terminal": "ws-terminal-idle", "agent": "ws-agent-idle", "browser": "ws-browser-idle"][page] ?? "chief-open"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // No person's name in a picture everyone sees ("New task on Mac Studio").
        app.launchEnvironment["CMUX_MOBILE_DEMO_PLAIN_MACS"] = "1"
        if look == .light { app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_THEME"] = "light" }
        if page == "browser" { app.launchEnvironment["CMUX_MOBILE_DEMO_BROWSER_URL"] = "https://cmux.com/?demo" }
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        return app
    }

    /// Nil once `page` is drawn, else why not.
    @MainActor
    private func settle(_ page: String, _ app: XCUIApplication) -> String? {
        // keep: demo drivers pace themselves and give the test no signal to wait on.
        Self.pause(6)
        guard page == "browser" else { return nil }
        // The live page has loaded once its GitHub link shows. `?demo` holds cmux.com's typed headline
        // still, with no cursor, so both looks say the same.
        let link = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "View on GitHub")).firstMatch
        guard link.waitForExistence(timeout: 30) else { return "cmux.com did not load" }
        // keep: the page's images arrive after its text, and nothing on screen marks them done.
        Self.pause(4)
        return nil
    }
}
