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
                // The chat has a turn: the switch asks first.
                confirmSwitch(app) { capture("ask") }
                XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                XCTAssertTrue((model.value as? String)?.contains("work@example.test") == true, app.debugDescription)
                open("work")
                let reset = item("Mac default")
                if !reset.exists || !reset.isHittable { work.swipeUp() }
                XCTAssertTrue(reset.waitForExistence(timeout: 5), app.debugDescription)
                capture("reset")
                reset.tap()
                confirmSwitch(app) {}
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
    private func confirmSwitch(_ app: XCUIApplication, _ shown: () -> Void) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), app.debugDescription)
        shown()
        alert.buttons["Switch Account"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
    }

    /// Mid-session only: an idle chat with a turn and a running one ask, Cancel keeps the account,
    /// and a chat with no message switches with no alert.
    @MainActor
    func testSwitchAsksOnlyMidSession() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for scenario in ["provider-routing-ask", "provider-routing-ask-running", "provider-routing-new"] {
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
                let model = all["agentChat.composer.model"]
                let alert = app.alerts.firstMatch
                if scenario == "provider-routing-new" {
                    XCTAssertTrue(model.waitForExistence(timeout: 20))
                    model.tap()
                    let account = all.matching(NSPredicate(format: "label BEGINSWITH 'Account'")).firstMatch
                    XCTAssertTrue(account.waitForExistence(timeout: 5), app.debugDescription)
                    account.tap()
                    let work = all.matching(NSPredicate(format: "label BEGINSWITH 'Work'")).firstMatch
                    XCTAssertTrue(work.waitForExistence(timeout: 5), app.debugDescription)
                    capture("new-accounts")
                    work.tap()
                    XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                    XCTAssertFalse(alert.exists)
                    XCTAssertTrue((model.value as? String)?.contains("work@example.test") == true, app.debugDescription)
                    capture("new-switched")
                } else {
                    XCTAssertTrue(alert.waitForExistence(timeout: 20), app.debugDescription)
                    XCTAssertTrue(alert.label.contains("work@example.test"))
                    let running = scenario == "provider-routing-ask-running"
                    let turnLine = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'The current turn stops now.'")).firstMatch
                    XCTAssertEqual(turnLine.exists, running)
                    capture(running ? "alert-running" : "alert-idle")
                    alert.buttons["Cancel"].tap()
                    XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
                    // At rest the composer is collapsed, its model pill inside.
                    let collapsed = app.buttons["agentChat.composer.collapsed"]
                    if collapsed.waitForExistence(timeout: 2) { collapsed.tap() }
                    XCTAssertTrue(model.waitForExistence(timeout: 5), app.debugDescription)
                    XCTAssertTrue((model.value as? String)?.contains("me@example.test") == true, app.debugDescription)
                    capture(running ? "cancelled-running" : "cancelled-idle")
                }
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
