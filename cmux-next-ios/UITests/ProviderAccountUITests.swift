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
                func open(_ suffix: String) {
                    XCTAssertTrue(model.waitForExistence(timeout: 10))
                    model.tap()
                    let account = item("Account")
                    XCTAssertTrue(account.waitForExistence(timeout: 5), app.debugDescription)
                    capture("menu-" + suffix)
                    account.tap()
                    XCTAssertTrue(item("Work (work@example.test)").waitForExistence(timeout: 5), app.debugDescription)
                    capture("accounts-" + suffix)
                }
                XCTAssertTrue(all["chatGallery.ready.provider-routing"].waitForExistence(timeout: 20))
                capture("composer")
                open("personal")
                XCTAssertFalse(item("Archive").isEnabled)
                item("Work (work@example.test)").tap()
                XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                XCTAssertTrue((model.value as? String)?.contains("work@example.test") == true, app.debugDescription)
                open("work")
                item("Mac default").tap()
                XCTAssertTrue(model.wait(for: \.isHittable, toEqual: true, timeout: 5))
                XCTAssertTrue((model.value as? String)?.contains("Mac default") == true)
                open("default")
            }
        }
    }
}
