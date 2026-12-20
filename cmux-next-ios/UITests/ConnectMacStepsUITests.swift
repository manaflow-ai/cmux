import XCTest

final class ConnectMacStepsUITests: UIStateCaptureCase {
    @MainActor
    func testUnregisteredMacStillExplainsHowToEnableConnections() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "light", "-cmux-mobile-demo", "connect-mac-no-account"]
        app.launch()
        defer { app.terminate() }

        let account = app.buttons["connect-mac.account"]
        XCTAssertTrue(account.waitForExistence(timeout: 30), "The account has no registered Macs.")
        let setting = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Allow iPhone Connections")).firstMatch
        XCTAssertTrue(setting.waitForExistence(timeout: 5), "An unregistered Mac may have connections disabled.")
        XCTAssertTrue(setting.isHittable, "The connection setting must be visible on the setup screen.")
        let signIn = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Sign in to cmux on your Mac")).firstMatch
        XCTAssertTrue(signIn.exists)
        XCTAssertTrue(app.descendants(matching: .any)["connect-mac.status"].exists)
        XCTAssertTrue(app.staticTexts["connect-mac.requirement"].label.contains("2.0.0"))
        attachShot(group: "Pairing", id: "workspaces", look: .light, miss: nil)
        XCTAssertTrue(account.isHittable, "Keep the Account Settings action available.")
    }

    // The untagged simulator app. The URL carries only synthetic data.
    private let classicLink = URL(string: "cmux-ios-dev.cmux.mobile://attach?v=1&payload=fixture")!

    @MainActor
    func testClassicLinkLeavesApprovalWithTheMac() {
        for look in Look.allCases {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                    "-cmuxMobile.settings.appearance", look.rawValue,
                                    "-cmux-mobile-setup-step", "pairMac", "-cmux-mobile-setup-never-paired"]
            app.launch()
            defer { app.terminate() }

            let cta = app.buttons["setup.pair-mac.cta"]
            XCTAssertTrue(cta.waitForExistence(timeout: 30))
            XCTAssertTrue(app.staticTexts["connect-mac.requirement"].label.contains("2.0.0"))
            attachShot(group: "Pairing", id: "waiting", look: look, miss: nil)
            app.open(classicLink)
            let help = app.alerts.firstMatch
            guard help.waitForExistence(timeout: 10) else { return XCTFail("Missing classic pairing help") }
            XCTAssertTrue(help.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "2.0.0")).firstMatch.exists)
            XCTAssertFalse(help.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "fixture")).firstMatch.exists)
            attachShot(group: "Pairing", id: "classic-link", look: look, miss: nil)
            help.buttons.firstMatch.tap()
            XCTAssertTrue(help.waitForNonExistence(timeout: 5))
            XCTAssertEqual(cta.label, "Not now")
            XCTAssertTrue(app.descendants(matching: .any)["connect-mac.status"].exists)
        }
    }

    @MainActor
    func testClassicLinkDoesNotSignIn() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                "-cmuxMobile.settings.appearance", "light"]
        app.launch()
        defer { app.terminate() }
        let welcome = app.descendants(matching: .any)["welcome.wordmark"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 30))
        app.open(classicLink)
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2))
        XCTAssertTrue(welcome.exists)
        attachShot(group: "Pairing", id: "signed-out", look: .light, miss: nil)
    }
}
