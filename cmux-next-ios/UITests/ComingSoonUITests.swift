import XCTest

/// The App Store pause (`ComingSoonGate`): with the remote flag on, Coming Soon covers the app,
/// sign-in included, and the App Review demo account still gets in.
///
/// The flag's states come from the DEBUG switch `coming-soon` (a developer build never reads the
/// production flag unless the switch says `remote`): `off` is the app, `on` acts as if the flag
/// were on, `remote` reads the flag endpoint, which `CMUX_MOBILE_COMING_SOON_URL` points at an
/// address nothing answers (offline). A stored answer comes in as `-cmuxMobile.comingSoon.flag`.
/// Every Coming Soon state is captured in light and dark for each look
/// (`cmux-next-ios-sim.sh test ui=ComingSoonUITests`, `device=ipad-13` for the iPad).
final class ComingSoonUITests: XCTestCase {
    private static let offline = "http://127.0.0.1:9/api/client-config"
    private static let looks: [XCUIDevice.Appearance] = [.light, .dark]

    override func setUp() { continueAfterFailure = true }

    @MainActor
    private func launch(switch value: String, signedIn: Bool, look: XCUIDevice.Appearance = .light,
                        style: String = "lockup", args: [String] = [], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look == .dark ? "dark" : "light",
                                "-cmuxMobile.setupComplete", "YES",
                                "-devswitch.coming-soon", value, "-devswitch.coming-soon.style", style] + args
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if !signedIn { app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1" }
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        return app
    }

    @MainActor
    private func shot(_ name: String) {
        let look = XCUIDevice.shared.appearance == .dark ? "dark" : "light"
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "coming-soon-\(name)-\(look)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func comingSoon(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["comingSoon.screen"].firstMatch
    }

    @MainActor
    private func welcome(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["Continue with Google"].firstMatch
    }

    /// Flag off: the app, signed out (Welcome) and signed in (Home), and no Coming Soon.
    @MainActor
    func testFlagOffShowsTheApp() {
        let signedOut = launch(switch: "off", signedIn: false)
        XCTAssertTrue(welcome(signedOut).waitForExistence(timeout: 20), "Welcome\n\(signedOut.debugDescription)")
        XCTAssertFalse(comingSoon(signedOut).exists, "flag off: no Coming Soon")
        signedOut.terminate()

        let signedIn = launch(switch: "off", signedIn: true)
        XCTAssertTrue(signedIn.tabBars.firstMatch.waitForExistence(timeout: 30), "Home\n\(signedIn.debugDescription)")
        XCTAssertFalse(comingSoon(signedIn).exists, "flag off: no Coming Soon")
        signedIn.terminate()
    }

    /// Flag on: Coming Soon signed out (with Sign In) and signed in (with the account and Sign Out),
    /// in light and dark, for every look. Sign In opens Welcome over it and Back returns.
    @MainActor
    func testFlagOnShowsComingSoon() {
        for style in ["lockup", "mark", "prompt"] {
            for look in Self.looks {
                let app = launch(switch: "on", signedIn: false, look: look, style: style)
                XCTAssertTrue(comingSoon(app).waitForExistence(timeout: 20), "\(style) \(look): Coming Soon\n\(app.debugDescription)")
                XCTAssertTrue(app.buttons["comingSoon.signIn"].exists, "\(style): Sign In")
                XCTAssertFalse(welcome(app).exists, "\(style): Welcome is under Coming Soon")
                XCTAssertFalse(app.tabBars.firstMatch.exists, "\(style): no app behind it")
                Self.pause(1)
                shot("\(style)-signed-out")
                app.terminate()

                let signedIn = launch(switch: "on", signedIn: true, look: look, style: style)
                XCTAssertTrue(comingSoon(signedIn).waitForExistence(timeout: 20), "\(style) \(look): signed-in Coming Soon")
                XCTAssertTrue(signedIn.buttons["comingSoon.signOut"].exists, "\(style): Sign Out")
                XCTAssertFalse(signedIn.tabBars.firstMatch.exists, "\(style): no Home behind it")
                Self.pause(1)
                shot("\(style)-signed-in")
                signedIn.terminate()
            }
        }
        // Sign In opens Welcome over Coming Soon; Back returns to it.
        for look in Self.looks {
            let app = launch(switch: "on", signedIn: false, look: look)
            XCTAssertTrue(app.buttons["comingSoon.signIn"].waitForExistence(timeout: 20))
            app.buttons["comingSoon.signIn"].tap()
            XCTAssertTrue(welcome(app).waitForExistence(timeout: 10), "Sign In opens Welcome\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["comingSoon.back"].exists, "Welcome over Coming Soon has Back")
            Self.pause(1.5)
            shot("lockup-sign-in")
            app.buttons["comingSoon.back"].tap()
            XCTAssertTrue(comingSoon(app).waitForExistence(timeout: 10), "Back returns to Coming Soon")
            app.terminate()
        }
    }

    /// Flag on, the App Review demo account: the app. Signed in at launch it opens Home; signed out
    /// it goes through Coming Soon's Sign In, signs in, and lands in the app, never back on Coming Soon.
    @MainActor
    func testFlagOnReviewDemoAccountSeesTheApp() {
        let demo = ["CMUX_MOBILE_REVIEW_DEMO": "1"]
        let signedIn = launch(switch: "on", signedIn: true, env: demo)
        XCTAssertTrue(signedIn.tabBars.firstMatch.waitForExistence(timeout: 30), "demo account: Home\n\(signedIn.debugDescription)")
        XCTAssertFalse(comingSoon(signedIn).exists, "demo account: no Coming Soon")
        shot("demo-account-home")
        signedIn.terminate()

        let reviewer = launch(switch: "on", signedIn: false, env: demo)
        XCTAssertTrue(reviewer.buttons["comingSoon.signIn"].waitForExistence(timeout: 20), "signed out: Coming Soon first")
        reviewer.buttons["comingSoon.signIn"].tap()
        XCTAssertTrue(welcome(reviewer).waitForExistence(timeout: 10))
        welcome(reviewer).tap()
        XCTAssertTrue(reviewer.tabBars.firstMatch.waitForExistence(timeout: 30), "demo account signed in: Home\n\(reviewer.debugDescription)")
        XCTAssertFalse(comingSoon(reviewer).exists, "demo account signed in: no Coming Soon")
        reviewer.terminate()
    }

    /// Offline, with the flag read on an earlier launch: that answer applies (here: on).
    @MainActor
    func testOfflineLaunchUsesTheStoredAnswer() {
        let app = launch(switch: "remote", signedIn: false, args: ["-cmuxMobile.comingSoon.flag", "YES"],
                         env: ["CMUX_MOBILE_COMING_SOON_URL": Self.offline])
        XCTAssertTrue(comingSoon(app).waitForExistence(timeout: 20), "stored on, offline: Coming Soon\n\(app.debugDescription)")
        app.terminate()

        let stored = launch(switch: "remote", signedIn: false, args: ["-cmuxMobile.comingSoon.flag", "NO"],
                            env: ["CMUX_MOBILE_COMING_SOON_URL": Self.offline])
        XCTAssertTrue(welcome(stored).waitForExistence(timeout: 20), "stored off, offline: Welcome")
        XCTAssertFalse(comingSoon(stored).exists)
        stored.terminate()
    }

    /// A first launch with no network and no stored answer: off (Welcome), after at most the
    /// 1.5 s hold on the launch mark.
    @MainActor
    func testFirstLaunchOfflineIsOff() {
        let app = launch(switch: "remote", signedIn: false, env: ["CMUX_MOBILE_COMING_SOON_URL": Self.offline])
        XCTAssertTrue(welcome(app).waitForExistence(timeout: 20), "first launch offline: Welcome\n\(app.debugDescription)")
        XCTAssertFalse(comingSoon(app).exists, "first launch offline: no Coming Soon")
        app.terminate()
    }

    private static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }
}
