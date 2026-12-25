import XCTest

/// Settings' root Appearance row names the card the Appearance page shows as chosen: with the
/// default mode it read "Automatic" while the page's selected card read "System", so the page
/// opened on a word the row had not used.
final class SettingsAppearanceRowUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAppearanceRowNamesTheChosenCard() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", "system",
                                "-cmux-mobile-tab", "settings", "-cmux-mobile-no-restore"]
        app.launch()
        defer { app.terminate() }
        let row = app.descendants(matching: .any)["settings.appearancePage"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Settings' Appearance row\n\(app.debugDescription)")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "settings-appearance-row"
        attachment.lifetime = .keepAlways
        add(attachment)
        let read = [row.label, row.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(read.contains("System"), "the row names the System card: \(read)")
        XCTAssertFalse(read.contains("Automatic"), "the row uses a word the Appearance page does not: \(read)")
    }
}
