import XCTest

/// The App Store choices on a simulator, without starting an uploader: Send crash reports and Share
/// diagnostics are native switches on the Settings root itself (the root's only switches), each stores its
/// own choice, and neither appears anywhere else.
final class DiagnosticsSharingUITests: XCTestCase {
    @MainActor func testRootSwitchStoresTheChoiceAndIsTheOnlyCopy() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings"]
        let choice = app.switches["settings.diagnostics.share"].firstMatch
        let crash = app.switches["settings.diagnostics.crashReports"].firstMatch
        app.launchArguments += ["-cmuxMobile.settings.appearance", "light"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        reveal(choice, in: app)
        // The footer: why, what is kept, and the policy.
        XCTAssertTrue(app.descendants(matching: .any)["settings.diagnostics.notice"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["settings.diagnostics.policy"].exists)
        XCTAssertTrue(crash.exists)
        if choice.value as? String == "0" { toggle(choice, expecting: "1") }
        if crash.value as? String == "0" { toggle(crash, expecting: "1") }
        capture(app, "root-enabled")
        toggle(choice, expecting: "0")
        // Turning usage off leaves crash reports alone; then crash reports go off on their own.
        XCTAssertEqual(crash.value as? String, "1")
        toggle(crash, expecting: "0")
        XCTAssertEqual(choice.value as? String, "0")
        capture(app, "root-disabled")
        toggle(choice, expecting: "1")
        XCTAssertEqual(crash.value as? String, "0")
        app.terminate()

        // The choice survives a relaunch.
        app.launchArguments = Array(app.launchArguments.dropLast()) + ["dark"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        reveal(choice, in: app)
        XCTAssertEqual(choice.value as? String, "1")
        XCTAssertEqual(crash.value as? String, "0")
        capture(app, "root-relaunch-dark")

        // Search finds the crash switch and lands on the root's row. The field shows at the top of the root.
        let field = app.searchFields.firstMatch
        for _ in 0..<12 where !field.exists { app.swipeDown(velocity: 500) }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Settings search field")
        field.tap()
        field.typeText("crash reports")
        let result = app.descendants(matching: .any)["settings.search.result.diagnostics.crashReports"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(crash.waitForExistence(timeout: 5))
        capture(app, "root-from-search")

        // No second copy on Privacy & Security or Help.
        for (row, title) in [("settings.privacy", "Privacy & Security"), ("settings.help", "Help")] {
            let link = app.descendants(matching: .any)[row].firstMatch
            reveal(link, in: app)
            link.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            XCTAssertFalse(app.switches["settings.diagnostics.share"].exists, "\(title) still has a Share diagnostics switch")
            XCTAssertFalse(app.switches["settings.diagnostics.crashReports"].exists, "\(title) has a Send crash reports switch")
            app.navigationBars[title].buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        }
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            app.swipeUp(velocity: 500)
        }
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            app.swipeDown(velocity: 500)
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
