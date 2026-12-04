import XCTest

/// Typing "/" at the largest accessibility text size froze the app on an iPhone 16e (I35 agent chat
/// audit, finding 1). The composer card and one command row there are taller than the room above
/// the keyboard; the slash list's cap was its own window y less a ceiling, the overflowing stack
/// moved with its own height, and SwiftUI re-laid it out forever inside the keyboard's layout pass
/// (the main thread at 100%, the screen frozen for minutes).
///
/// Run it on the small phone, where the old code hangs: `cmux-next-ios-sim.sh test
/// ui=AgentChatSlashLargeTextUITests device=iPhone,16e video`. On a taller phone the stack fits and
/// the old code passes too. It drives the DEBUG agent chat gallery's `composer-slash` state (the
/// shipping composer, a mock agent, "/" typed and the field focused).
final class AgentChatSlashLargeTextUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSlashListAtLargestTextSizeKeepsTheAppResponsive() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-cmux-mobile-agent-chat-gallery", "composer-slash",
            "-cmux-mobile-gallery-appearance", "light",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.composer-slash"].waitForExistence(timeout: 30),
                      "the gallery's slash state never became ready")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the composer never took the keyboard")
        dismissKeyboardIntro(app)
        // The list over the keyboard, held for the recording.
        Thread.sleep(forTimeInterval: 2)
        shot(app, "slash-ax5__open")

        // A hung main thread answers no query and takes no key: the field must take one.
        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "no composer field")
        XCTAssertEqual(field.value as? String, "/")
        app.typeText("s")
        let typed = NSPredicate(format: "value == %@", "/s")
        wait(for: [XCTNSPredicateExpectation(predicate: typed, object: field)], timeout: 15)

        // The list still lists the commands that start with "s".
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "/s")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no slash command row for /s")
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "slash-ax5__typed")
    }

    /// A new simulator's first keyboard shows the system's slide-to-type introduction over the
    /// app; it is not the app's, so it is dismissed first.
    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                Thread.sleep(forTimeInterval: 0.8)
                return
            }
        }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
