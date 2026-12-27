import XCTest

/// The real composer and menu with a fixed, offline chat. No provider or paired device.
final class ProviderAccountUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.appearance = .light }

    @MainActor
    func testAccountMenu() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for size in ["default", "ax5"] {
                let app = XCUIApplication()
                let key = "routing__\(look)__\(size)__"
                app.launchArguments = ["-cmux-mobile-agent-chat-gallery", "provider-routing",
                                       "-cmux-mobile-gallery-appearance", look]
                if size == "ax5" {
                    app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
                }
                app.launch()
                defer { app.terminate() }
                let all = app.descendants(matching: .any)
                func capture(_ suffix: String) {
                    let attachment = XCTAttachment(screenshot: app.screenshot())
                    attachment.name = key + suffix
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                func item(_ name: String) -> XCUIElement {
                    all.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
                }
                let model = all["agentChat.composer.model"]
                let work = all.matching(NSPredicate(
                    format: "label BEGINSWITH %@ AND label CONTAINS %@", "Work", "work@example.test"
                )).firstMatch
                func open(_ suffix: String) {
                    XCTAssertTrue(model.waitForExistence(timeout: 10))
                    model.tap()
                    let account = item("Account")
                    XCTAssertTrue(account.waitForExistence(timeout: 5), app.debugDescription)
                    capture("menu-" + suffix)
                    account.tap()
                    let personal = item("Personal")
                    XCTAssertTrue(personal.waitForExistence(timeout: 5), app.debugDescription)
                    capture("accounts-" + suffix)
                    if !work.exists || !work.isHittable { personal.swipeUp(velocity: .slow) }
                    XCTAssertTrue(work.waitForExistence(timeout: 5), app.debugDescription)
                }
                XCTAssertTrue(all["chatGallery.ready.provider-routing"].waitForExistence(timeout: 20))
                capture("composer")
                open("personal")
                if size == "default" { XCTAssertFalse(item("Archive").isEnabled) }
                work.tap()
                XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                XCTAssertTrue((model.value as? String)?.contains("work@example.test") == true, app.debugDescription)
                open("work")
                let reset = item("Mac default")
                if !reset.exists || !reset.isHittable { work.swipeUp() }
                XCTAssertTrue(reset.waitForExistence(timeout: 5), app.debugDescription)
                capture("reset")
                reset.tap()
                XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                XCTAssertTrue((model.value as? String)?.contains("Mac default") == true)
                open("default")
                if !reset.exists || !reset.isHittable { work.swipeUp() }
                XCTAssertTrue(reset.waitForExistence(timeout: 5), app.debugDescription)
                capture("restored")
            }
        }
    }


    @MainActor
    func testRefusalAndNoAlternatives() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for scenario in ["provider-routing-refused", "composer-draft"] {
                let app = XCUIApplication()
                app.launchArguments = ["-cmux-mobile-agent-chat-gallery", scenario,
                                       "-cmux-mobile-gallery-appearance", look]
                app.launch()
                defer { app.terminate() }
                let all = app.descendants(matching: .any)
                func capture(_ suffix: String) {
                    let attachment = XCTAttachment(screenshot: app.screenshot())
                    attachment.name = "routing__\(look)__default__\(suffix)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                XCTAssertTrue(all["chatGallery.ready.\(scenario)"].waitForExistence(timeout: 20))
                if scenario == "provider-routing-refused" { capture("refused") }
                all["agentChat.composer.model"].tap()
                // By its words: iOS gives a submenu's row no identifier.
                let account = all.matching(NSPredicate(format: "label BEGINSWITH 'Account'")).firstMatch
                if scenario == "composer-draft" {
                    // The menu is open: the model in force is its first row.
                    XCTAssertTrue(app.buttons["Opus 5.5"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
                    XCTAssertFalse(account.exists)
                    capture("no-choices")
                } else {
                    XCTAssertTrue(account.waitForExistence(timeout: 5))
                    account.tap()
                    let disabled = all.matching(NSPredicate(format: "label CONTAINS 'Turned off'")).firstMatch
                    XCTAssertTrue(disabled.waitForExistence(timeout: 5))
                    XCTAssertFalse(disabled.isEnabled)
                    capture("turned-off")
                }
            }
        }
    }
}
