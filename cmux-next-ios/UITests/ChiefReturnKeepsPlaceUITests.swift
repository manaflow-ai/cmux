import XCTest

/// Aziz, 2026-12-18: coming back to the app after a minute or more and at once tapping the composer or
/// scrolling up, the conversation jumped back to the bottom and the keyboard went down. After a while
/// in the background the link to the Mac is new: Chief goes offline on that Mac, then the new link's
/// backend replaces the offline one. The `chief-relink` scene makes both swaps on every return, as
/// the link's coordinator does (ChiefRelinkDemo.swift), so no real wait in the background is needed.
///
/// Both tests watch the whole reconnect before they judge: the place read mid-history stays where it
/// was, and the field tapped right after the return keeps the keyboard and takes what is typed.
final class ChiefReturnKeepsPlaceUITests: XCTestCase {
    /// The scene's link comes back 2 s after the return; this waits past it.
    private let pastRelink: TimeInterval = 5

    override func setUp() {
        continueAfterFailure = false
    }

    /// Scrolled up into older messages, away and back: the same message sits at the same height
    /// after the link is new.
    @MainActor
    func testTheReadingPlaceStaysThroughTheReconnect() throws {
        let app = launch()
        let newest = app.descendants(matching: .any)["conversation.bubble.msg_local_8"].firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 30), "Chief's newest message\n\(app.debugDescription)")
        pause(1.0)
        // Up into the older lines, as a reader drags the transcript down.
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        }
        pause(1.5)
        let anchor = try XCTUnwrap(visibleOlderBubble(in: app), "an older message on screen\n\(app.debugDescription)")
        let before = anchor.frame
        attach(app, "1-scrolled-up")

        away(app)
        attach(app, "2-back")
        pause(pastRelink)
        attach(app, "3-after-reconnect")

        XCTAssertTrue(anchor.exists, "the message read before is still in the transcript\n\(app.debugDescription)")
        let after = anchor.frame
        XCTAssertEqual(after.minY, before.minY, accuracy: 2,
                       "the message read before stays at the same height (before \(before), after \(after))")
    }

    /// Back from the background, the composer tapped at once: after the link is new, the keyboard is
    /// still up and typing still goes into the field.
    @MainActor
    func testTheComposerKeepsItsKeyboardThroughTheReconnect() throws {
        let app = launch()
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        pause(1.0)

        away(app)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard came up\n\(app.debugDescription)")
        field.typeText("Hi")
        attach(app, "1-typing-after-return")
        pause(pastRelink)
        attach(app, "2-after-reconnect")

        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard is still up after the reconnect\n\(app.debugDescription)")
        // Typed into the element with keyboard focus (XCUIElement.typeText fails on a field without it).
        field.typeText("a")
        XCTAssertEqual(app.textViews["conversation.composer.text"].value as? String, "Hia",
                       "typing still goes into the same field")
    }

    // MARK: Helpers

    @MainActor
    private func launch() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-relink",
                                "-cmux-mobile-chief-long-history"]
        app.launch()
        return app
    }

    /// To the Home Screen and back, as from the app switcher.
    @MainActor
    private func away(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "in the background")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in front")
    }

    /// An older message wholly on screen, in the middle band of the transcript.
    @MainActor
    private func visibleOlderBubble(in app: XCUIApplication) -> XCUIElement? {
        let screen = app.windows.firstMatch.frame
        for index in stride(from: 40, through: 1, by: -1) {
            let bubble = app.descendants(matching: .any)["conversation.bubble.msg_local_older_\(index)"].firstMatch
            guard bubble.exists else { continue }
            let frame = bubble.frame
            if frame.minY > screen.height * 0.25, frame.maxY < screen.height * 0.7 { return bubble }
        }
        return nil
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
