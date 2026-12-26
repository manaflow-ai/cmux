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
        let windowed = UIDevice.current.userInterfaceIdiom == .pad && useApps("Full Screen Apps")
        defer { if windowed { _ = useApps("Windowed Apps") } }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            for look in Look.allCases {
                for page in ["terminal", "agent", "chief", "browser"] {
                    device.appearance = look.device
                    device.orientation = orientation
                    let app = open(page, look: look, sideways: orientation != .portrait)
                    defer { app.terminate() }
                    let window = app.windows.firstMatch.frame.size
                    // A phone's screen keeps the app upright: there is one picture, not two.
                    if orientation != .portrait, window.width <= window.height { return }
                    let miss = settle(page, app)
                    let id = "\(page)-\(Int(window.width))x\(Int(window.height))"
                    let shot = XCTAttachment(screenshot: page == "browser" ? still(app) : Self.display(of: app))
                    shot.lifetime = .keepAlways
                    shot.name = (miss == nil ? "uistate" : "uimiss") + "~~tour~~\(id)~~\(look.rawValue)" + (miss.map { "~~\($0)" } ?? "")
                    add(shot)
                    if let miss { XCTFail("\(id), \(look.rawValue): \(miss)") }
                }
            }
        }
    }

    @MainActor
    private func open(_ page: String, look: Look, sideways: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        // As much sample content as fits the display's height (`DemoTour`), so nothing is cut by a bar.
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size
        let short = min(screen.width, screen.height)
        // A phone's screen under 600 pt keeps the app upright (`IntroDisplay`).
        let height = sideways && short >= 600 ? short : max(screen.width, screen.height)
        app.launchEnvironment["CMUX_MOBILE_DEMO_TOUR"] = "\(Int(height))"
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

    /// Picks how an iPad shows apps in Settings. In windowed apps every screenshot has the window's resize
    /// handle in its corner. False (and a picture of Settings) when the choice isn't found; the tour goes on.
    @MainActor
    private func useApps(_ choice: String) -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { settings.terminate() }
        let row = settings.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Multitasking'")).firstMatch
        let option = settings.descendants(matching: .any).matching(NSPredicate(format: "label == %@", choice)).firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) { settings.swipeUp() }
        if row.waitForExistence(timeout: 5) { row.tap() }
        let found = option.waitForExistence(timeout: 5)
        if found { option.tap(); Self.pause(1) }
        let shot = XCTAttachment(screenshot: Self.display(of: settings))
        shot.lifetime = .keepAlways
        shot.name = "settings~~\(choice)~~\(found ? "picked" : "missing")"
        add(shot)
        if !found {
            let tree = XCTAttachment(string: settings.debugDescription)
            tree.lifetime = .keepAlways
            tree.name = "settings-tree"
            add(tree)
        }
        return found
    }

    /// A picture of the display between two changes of cmux.com's headline, whose words fade into each other:
    /// one taken while the page was the same before and after. Only the page is compared, as an iPad's
    /// workspace list beside it always moves.
    @MainActor
    private func still(_ app: XCUIApplication) -> XCUIScreenshot {
        let page = app.webViews.firstMatch
        var before = page.screenshot().pngRepresentation
        var shot = Self.display(of: app)
        for _ in 0..<15 {
            let after = page.screenshot().pngRepresentation
            if after == before { return shot }
            Self.pause(0.4)
            before = page.screenshot().pngRepresentation
            shot = Self.display(of: app)
        }
        return shot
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
        if !link.waitForExistence(timeout: 30) {
            // The live site can miss one load: once more, from the start.
            app.launch()
            guard link.waitForExistence(timeout: 45) else { return "cmux.com did not load" }
        }
        // keep: the page's images arrive after its text, and nothing on screen marks them done.
        Self.pause(4)
        return nil
    }
}
