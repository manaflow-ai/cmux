import XCTest

/// Settings → Chief → Phone Number (plans/cmux-next/chief-phone-call-DESIGN.md section 5), drawn by the
/// production page over the DEBUG rig (`CMUX_MOBILE_CHIEF_PHONE_DEMO`, ChiefPhoneDemo.swift): every state,
/// light and dark, plus the way in (Settings → Chief, and search for "number"), owner verification from the
/// field to the code, and the Release Number confirmation
/// (`cmux-next-ios-sim.sh test ui=ChiefPhoneCaptureUITests`).
final class ChiefPhoneCaptureUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Each state and the element that proves it drew.
    private static let states: [(name: String, marker: String)] = [
        ("notConfigured", "settings.chiefPhone.notConfigured"),
        ("off", "settings.chiefPhone.getNumber"),
        ("provisioning", "settings.chiefPhone.provisioning"),
        ("activeUnverified", "settings.chiefPhone.ownerField"),
        ("verifying", "settings.chiefPhone.code"),
        ("active", "settings.chiefPhone.owner"),
        ("paused", "settings.chiefPhone.pause"),
        ("macOffline", "settings.chiefPhone.mac"),
        ("voicemail", "settings.chiefPhone.voicemail"),
        ("failed", "settings.chiefPhone.failed"),
    ]

    @MainActor func testEveryStateLight() { walk(.light, "light") }

    @MainActor func testEveryStateDark() { walk(.dark, "dark") }

    @MainActor func testReachableFromSettingsAndSearch() {
        let app = launch("active", appearance: .light, name: "light", page: nil)
        defer { app.terminate() }
        let chief = app.buttons["settings.chief.row"]
        XCTAssertTrue(chief.waitForExistence(timeout: 30), "Chief row on the Settings root\n\(app.debugDescription)")
        chief.tap()
        let phone = app.buttons["settings.chief.phone"]
        XCTAssertTrue(phone.waitForExistence(timeout: 10), "Phone Number row on Settings → Chief\n\(app.debugDescription)")
        shot(app, "light-00-chief")
        phone.tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.chiefPhone.number"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()

        // The root's search field hides until the list is pulled down (SettingsPushGalleryUITests does the same).
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 5) { app.swipeDown(velocity: 1500) }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "search field\n\(app.debugDescription)")
        field.tap()
        field.typeText("number")
        let result = app.buttons["settings.search.result.chief.phone"]
        XCTAssertTrue(result.waitForExistence(timeout: 10), "search finds Phone Number\n\(app.debugDescription)")
        shot(app, "light-00-search-number")
    }

    @MainActor
    private func walk(_ appearance: XCUIDevice.Appearance, _ name: String) {
        for (index, state) in Self.states.enumerated() {
            let app = launch(state.name, appearance: appearance, name: name, page: "chiefPhone")
            let marker = app.descendants(matching: .any)[state.marker].firstMatch
            XCTAssertTrue(marker.waitForExistence(timeout: 30), "\(state.name): \(state.marker)\n\(app.debugDescription)")
            let prefix = String(format: "%@-%02d-%@", name, index + 1, state.name)
            shot(app, prefix)

            switch state.name {
            case "activeUnverified":
                // Enter the owner's number: the page turns to the code to call in with.
                let field = app.textFields["settings.chiefPhone.ownerField"]
                field.tap()
                field.typeText("4155550187")
                app.buttons["settings.chiefPhone.verify"].tap()
                XCTAssertTrue(app.descendants(matching: .any)["settings.chiefPhone.code"].waitForExistence(timeout: 10),
                              "the code after Verify\n\(app.debugDescription)")
                shot(app, prefix + "-entered")
            case "active", "voicemail":
                app.swipeUp()
                XCTAssertTrue(app.buttons["settings.chiefPhone.release"].waitForExistence(timeout: 5))
                shot(app, prefix + "-more")
                if state.name == "active" {
                    app.buttons["settings.chiefPhone.release"].tap()
                    XCTAssertTrue(app.staticTexts["Release this number?"].waitForExistence(timeout: 5),
                                  "Release confirmation\n\(app.debugDescription)")
                    shot(app, prefix + "-release")
                }
            default:
                break
            }
            app.terminate()
        }
    }

    @MainActor
    private func launch(_ state: String, appearance: XCUIDevice.Appearance, name: String, page: String?) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHIEF_PHONE_DEMO"] = state
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", name, "-cmux-mobile-no-restore",
                                "-cmux-mobile-tab", "settings"]
        if let page { app.launchArguments += ["-cmux-mobile-settings-page", page] }
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        return app
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
