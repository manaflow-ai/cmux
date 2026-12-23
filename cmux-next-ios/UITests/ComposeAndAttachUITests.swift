import XCTest

/// Aziz, 2026-12-21: the + at the bottom right of Workspaces is a compose button, and the composer
/// bar beside it leads with a + that attaches, where the agent's mark was. The compose button still
/// opens the same panel; + offers photos, camera and files without opening the composer; what is
/// picked opens the card on it, a cancelled picker leaves the capsule as it was, and the agent is
/// picked from the open card's model chip. Real touches and the system's own pickers, light and dark.
final class ComposeAndAttachUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testComposeButtonOpensItsPanelLight() { composePanel(.light) }
    @MainActor func testComposeButtonOpensItsPanelDark() { composePanel(.dark) }
    @MainActor func testAttachFromTheCapsuleLight() { attachFromRest(.light) }
    @MainActor func testAttachFromTheCapsuleDark() { attachFromRest(.dark) }

    /// With no agent to start, the capsule says so and its + takes no tap.
    @MainActor
    func testPlusIsOffWhenNothingCanStart() {
        let app = launch(.light, extra: ["-cmux-mobile-no-agents"])
        let attach = plus(app)
        XCTAssertTrue(attach.waitForExistence(timeout: 30), "the capsule's +\n\(app.debugDescription)")
        XCTAssertFalse(attach.isEnabled, "nothing to attach to: + is off")
        shoot("light-no-agents")
    }

    @MainActor
    private func composePanel(_ appearance: XCUIDevice.Appearance) {
        let app = launch(appearance)
        let mode = appearance == .dark ? "dark" : "light"
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "the compose button\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-1-rest")
        assertMatchesSearch(app, new)
        new.tap()
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the same New Workspace panel\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-2-compose-panel")
        app.terminate()
    }

    @MainActor
    private func attachFromRest(_ appearance: XCUIDevice.Appearance) {
        let app = launch(appearance)
        let mode = appearance == .dark ? "dark" : "light"
        let attach = plus(app)
        XCTAssertTrue(attach.waitForExistence(timeout: 30), "the capsule's +\n\(app.debugDescription)")
        let send = app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
        let card = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer").firstMatch
        XCTAssertGreaterThanOrEqual(attach.frame.width, 44, "a full touch target: \(attach.frame)")
        XCTAssertLessThan(attach.frame.maxX, card.frame.midX, "+ leads the capsule: \(attach.frame) in \(card.frame)")

        // The menu opens over the capsule; the composer stays closed under it.
        attach.tap()
        let photos = row(app, "photos")
        XCTAssertTrue(photos.waitForExistence(timeout: 5), "Photos & Videos\n\(app.debugDescription)")
        XCTAssertTrue(row(app, "camera").exists, "Camera")
        XCTAssertTrue(row(app, "files").exists, "Files")
        XCTAssertFalse(send.exists, "+ attaches; it doesn't open the composer")
        settle()
        shoot("\(mode)-3-attach-menu-at-rest")

        // Cancelled: the capsule is as it was.
        photos.tap()
        let image = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'PXGGridLayout-Info' AND label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 15), "the photo picker\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-4-photo-picker")
        let cancel = app.buttons["Cancel"].firstMatch.exists ? app.buttons["Cancel"].firstMatch : app.buttons["Close"].firstMatch
        cancel.tap()
        XCTAssertTrue(waitUntil(5) { !image.exists }, "the picker left")
        settle()
        XCTAssertFalse(send.exists, "a cancelled picker leaves the composer closed\n\(app.debugDescription)")

        // Picked: the card opens on the photo.
        attach.tap()
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        settle()
        photos.tap()
        XCTAssertTrue(image.waitForExistence(timeout: 15), "the photo picker's photos\n\(app.debugDescription)")
        settle()
        // By coordinate: the picker reports its cells not hittable, though a tap there picks them.
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        settle()
        let add = app.buttons["Add"].firstMatch.exists ? app.buttons["Add"].firstMatch : app.buttons["Done"].firstMatch
        add.tap()
        XCTAssertTrue(send.waitForExistence(timeout: 10), "the card opens on what was attached\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Remove photo"].firstMatch.waitForExistence(timeout: 10), "the photo in the card")
        let agent = app.buttons.matching(identifier: "workspaces.inlineComposer.agent").firstMatch
        XCTAssertTrue(agent.exists, "the agent is picked in the open card")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "ready to type\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-5-open-with-photo")
        agent.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Codex'")).firstMatch.waitForExistence(timeout: 5),
                      "every agent in the chip's menu\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-6-agent-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        settle()

        // Closed again: + and the count of what it carries.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(waitUntil(5) { !send.exists }, "the composer closed")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.attachmentCount").firstMatch
            .waitForExistence(timeout: 5), "the capsule counts the photo")
        XCTAssertEqual(attach.value as? String, "1 photo", "+ says what is attached")
        settle()
        shoot("\(mode)-7-rest-with-photo")

        // Files opens the system's document browser.
        attach.tap()
        XCTAssertTrue(row(app, "files").waitForExistence(timeout: 5))
        settle()
        row(app, "files").tap()
        XCTAssertTrue(waitUntil(15) { app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].exists
            || app.buttons["Browse"].exists || app.staticTexts["Recents"].exists }, "the file browser\n\(app.debugDescription)")
        settle()
        shoot("\(mode)-8-files")
        app.terminate()
    }

    /// The compose button is as large as the bar's Search button (Aziz, 2026-12-22), and on one
    /// center line with it: down the screen over it, across it beside it (the bar on a rail).
    @MainActor
    private func assertMatchesSearch(_ app: XCUIApplication, _ new: XCUIElement) {
        let search = app.buttons["Search"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "the bar's Search\n\(app.debugDescription)")
        let (button, glass) = (new.frame, search.frame)
        let text = "compose \(button), search \(glass), window \(app.windows.firstMatch.frame)"
        let note = XCTAttachment(string: text)
        note.name = "compose-search-frames"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertEqual(button.width, glass.width, accuracy: 1, text)
        XCTAssertEqual(button.height, glass.height, accuracy: 1, text)
        if glass.minX < button.maxX, glass.minY >= button.maxY {
            XCTAssertEqual(button.midX, glass.midX, accuracy: 1, text)
        } else if glass.minY < button.maxY {
            XCTAssertEqual(button.midY, glass.midY, accuracy: 1, text)
        }
    }

    // MARK: Helpers

    @MainActor
    private func plus(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: "workspaces.inlineComposer.attach").firstMatch
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(identifier: "workspaces.inlineComposer.attach.\(name)").firstMatch
    }

    @MainActor
    private func launch(_ appearance: XCUIDevice.Appearance, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-reset-folder-access"] + extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func waitUntil(_ timeout: TimeInterval, _ check: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !check() && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        return check()
    }

    /// The morph, a menu and the keyboard settle in under half a second.
    private func settle() { Thread.sleep(forTimeInterval: 0.9) }

    @MainActor
    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "compose-attach-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
