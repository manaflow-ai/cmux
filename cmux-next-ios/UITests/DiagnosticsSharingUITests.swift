import XCTest

/// The App Store choice on a simulator, without starting an uploader.
final class DiagnosticsSharingUITests: XCTestCase {
    /// Settings → Privacy & Security's title: the page with the choice since the root became a list of pages.
    private static let privacy = "Privacy & Security"

    @MainActor func testSettingsAndHelpShareOnePreference() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                // Settings → Privacy & Security, the page that holds the choice.
                                "-cmux-mobile-settings-page", "privacy"]
        let choice = app.switches["settings.diagnostics.share"].firstMatch
        app.launchArguments += ["-cmuxMobile.settings.appearance", "light"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars[Self.privacy].waitForExistence(timeout: 30))
        reveal(choice, in: app)
        let policy = app.descendants(matching: .any)["settings.diagnostics.policy"].firstMatch
        XCTAssertTrue(policy.waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["settings.diagnostics.notice"].exists)
        if choice.value as? String == "0" { toggle(choice, expecting: "1") }
        capture(app, "settings-enabled")
        toggle(choice, expecting: "0")
        capture(app, "settings-disabled")
        app.terminate()

        app.launchArguments = Array(app.launchArguments.dropLast()) + ["dark"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars[Self.privacy].waitForExistence(timeout: 30))
        reveal(choice, in: app)
        XCTAssertEqual(choice.value as? String, "0")
        capture(app, "settings-disabled-relaunch")
        app.navigationBars[Self.privacy].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let help = app.descendants(matching: .any)["settings.help"].firstMatch
        reveal(help, in: app)
        help.tap()
        XCTAssertTrue(app.navigationBars["Help"].waitForExistence(timeout: 10))
        reveal(choice, in: app)
        XCTAssertEqual(choice.value as? String, "0")
        XCTAssertTrue(app.descendants(matching: .any)["settings.diagnostics.notice"].waitForExistence(timeout: 5))
        capture(app, "help-disabled")
        toggle(choice, expecting: "1")
        app.navigationBars["Help"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let privacy = app.descendants(matching: .any)["settings.privacy"].firstMatch
        for _ in 0..<8 {
            if privacy.exists && privacy.isHittable { break }
            app.swipeDown(velocity: 500)
        }
        privacy.tap()
        XCTAssertTrue(app.navigationBars[Self.privacy].waitForExistence(timeout: 10))
        reveal(choice, in: app)
        XCTAssertEqual(choice.value as? String, "1")
        capture(app, "settings-enabled-from-help")
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            app.swipeUp(velocity: 500)
        }
        XCTFail("Could not scroll to \(element)")
    }

    @MainActor private func toggle(_ element: XCUIElement, expecting value: String) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
