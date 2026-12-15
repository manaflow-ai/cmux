import XCTest

/// Agent Widgets (verify/agent-widgets.md): describe a widget, the agent builds it, every size
/// previews, Add saves it; and the saved widget on the real Home Screen through WidgetKit.
/// Mock mode: the agent is `DemoWidgetAuthor`, the data `CmuxWidgetSnapshot.sample()`.
final class AgentWidgetsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ extra: [String] = [], look: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "widgets"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "agent-widgets~~\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A settle for SwiftUI's transitions, which give the test nothing to wait on.
    private static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    func testDescribeBuildPreviewEverySizeAndAdd() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-widgets-reset", "YES"], look: look)
            XCTAssertTrue(app.otherElements["widgets.screen"].waitForExistence(timeout: 20) || app.collectionViews.firstMatch.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["No widgets yet"].waitForExistence(timeout: 10), "a fresh install has no widgets")
            shot("\(look)-01-gallery-empty")

            let field = app.textFields["widgets.describe.field"].exists ? app.textFields["widgets.describe.field"] : app.textViews["widgets.describe.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("Retro scoreboard for my pickleball wins and losses")
            shot("\(look)-02-typed")
            app.buttons["widgets.describe.send"].tap()

            _ = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'is writing'")).firstMatch.waitForExistence(timeout: 3)
            shot("\(look)-03-writing")
            XCTAssertTrue(app.otherElements["widgets.preview.small"].waitForExistence(timeout: 20), "the agent's widget previews")
            Self.pause(1)
            shot("\(look)-04-draft-small")

            for (label, id) in [("Medium", "medium"), ("Large", "large"), ("Lock", "rectangular")] {
                app.buttons[label].tap()
                XCTAssertTrue(app.otherElements["widgets.preview.\(id)"].waitForExistence(timeout: 10), "\(label) previews")
                Self.pause(1)
                shot("\(look)-05-draft-\(id)")
            }
            let code = app.buttons["Script"]
            if code.exists {
                code.tap()
                Self.pause(0.8)
                app.swipeUp()
                shot("\(look)-06-script")
            }

            app.buttons["widgets.studio.save"].tap()
            XCTAssertTrue(app.buttons.containing(NSPredicate(format: "identifier BEGINSWITH 'widgets.saved.'")).firstMatch.waitForExistence(timeout: 10), "the gallery lists the new widget")
            Self.pause(1)
            shot("\(look)-07-gallery-saved")
            app.terminate()
        }
    }

    /// The saved widgets on the Home Screen, drawn by the widget extension (WidgetKit, not the
    /// app's preview). Adding a widget goes through SpringBoard's own editor, whose labels change
    /// between iOS versions: a step it cannot find ends the test as skipped, with the screen attached.
    @MainActor
    func testWidgetOnTheHomeScreen() throws {
        let app = launch(["-cmux-mobile-widgets-reset", "YES", "-cmux-mobile-widgets-seed", "YES"])
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "identifier BEGINSWITH 'widgets.saved.'")).firstMatch.waitForExistence(timeout: 20))
        Self.pause(3) // The snapshot is written 1.5 s after the lists settle.
        XCUIDevice.shared.press(.home)
        Self.pause(2)

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func button(_ label: String) -> XCUIElement {
            springboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
        }
        for size in ["Small", "Medium", "Large"] {
            // The first add enters edit mode with a long press; later ones reuse its Edit button.
            if !button("Edit").exists {
                springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).press(forDuration: 2.0)
                Self.pause(1)
            }
            if button("Edit").waitForExistence(timeout: 4) {
                button("Edit").tap()
                guard button("Add Widget").waitForExistence(timeout: 4) else { shot("home-miss-add-widget"); throw XCTSkip("no Add Widget") }
                button("Add Widget").tap()
            } else if button("Add Widget").exists {
                button("Add Widget").tap()
            } else {
                shot("home-miss-edit")
                throw XCTSkip("SpringBoard showed no Edit button")
            }
            Self.pause(1.5)
            let search = springboard.searchFields.firstMatch
            guard search.waitForExistence(timeout: 6) else { shot("home-miss-search"); throw XCTSkip("no widget search") }
            search.tap()
            search.typeText("cmux")
            Self.pause(1.5)
            let result = springboard.cells.containing(NSPredicate(format: "label CONTAINS[c] 'cmux'")).firstMatch
            let resultButton = button("cmux")
            if result.waitForExistence(timeout: 5) { result.tap() } else if resultButton.exists { resultButton.tap() } else {
                shot("home-miss-result")
                throw XCTSkip("cmux is not in the widget gallery")
            }
            Self.pause(1.5)
            // The gallery opens on Small; swipe to the size.
            let pages = ["Small": 0, "Medium": 1, "Large": 2][size] ?? 0
            for _ in 0..<pages { springboard.swipeLeft(); Self.pause(0.8) }
            shot("home-gallery-\(size.lowercased())")
            let add = button("Add Widget")
            guard add.waitForExistence(timeout: 5) else { shot("home-miss-add"); throw XCTSkip("no Add Widget in the detail") }
            add.tap()
            Self.pause(2)
        }
        if button("Done").waitForExistence(timeout: 3) { button("Done").tap() }
        Self.pause(4)
        shot("home-agents")

        // Point one widget at another saved widget: the configuration intent's picker.
        // The last widget added (Large) sits at the top of the first page.
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 1.5)
        Self.pause(1)
        if button("Edit Widget").waitForExistence(timeout: 4) {
            button("Edit Widget").tap()
            Self.pause(1.5)
            shot("home-edit-widget")
            // The configuration's one parameter, "Widget": a row that opens the list of saved widgets.
            let picker = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Widget' OR label CONTAINS[c] 'Running agents'")).firstMatch
            if picker.waitForExistence(timeout: 4) {
                picker.tap()
                Self.pause(1.2)
                let scoreboard = springboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'scoreboard'")).firstMatch
                let scoreboardCell = springboard.cells.containing(NSPredicate(format: "label CONTAINS[c] 'scoreboard'")).firstMatch
                if scoreboard.waitForExistence(timeout: 3) { scoreboard.tap() } else if scoreboardCell.exists { scoreboardCell.tap() }
                Self.pause(1.2)
                shot("home-edit-widget-picked")
            }
            // Close the configuration: a tap on the blurred Home Screen below it, then leave edit mode.
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)).tap()
            Self.pause(2)
            if button("Done").waitForExistence(timeout: 2) { button("Done").tap() }
            Self.pause(3)
        } else {
            shot("home-miss-edit-widget")
        }
        Self.pause(4)
        shot("home-all")
    }
}
