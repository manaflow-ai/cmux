import XCTest

/// Settings > Internal, the page only cmux INTERNAL has (`InternalSettings.isAvailable`; a DEBUG build
/// shows it with `CMUX_MOBILE_INTERNAL_SETTINGS=1`, as a simulator has no TestFlight build).
///
/// - Root Settings has one Internal row and none of the page's controls inline; the row opens the
///   Internal page with every control on it, light and dark.
/// - Picking the other Workspaces scroll indicator checks it and says it applies at the next launch;
///   picking the first again takes that back.
/// - Without the gate there is no Internal row, and the page's launch route opens nothing.
/// - Frames of the root row and the page at the largest accessibility text size (AX5).
final class InternalSettingsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let row = "settings.internal"
    /// The page's controls: the old inline picker's id, and each choice on the page.
    static let inlinePicker = "settings.internal.workspacesIndicator"
    static let choices = ["app", "length"].map { "settings.internal.workspacesIndicator.\($0)" }
    static let ax5 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    @MainActor func testRootRowOpensInternalPageLight() { rowOpensPage("light") }
    @MainActor func testRootRowOpensInternalPageDark() { rowOpensPage("dark") }

    @MainActor func testNoInternalRowWithoutTheGate() {
        let app = launch("light", gated: false)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "Settings root\n\(app.debugDescription)")
        pause(1.5)
        var step = 0
        while step < 8 {
            XCTAssertFalse(app.descendants(matching: .any)[Self.row].exists, "no Internal row without the gate (screen \(step))")
            XCTAssertFalse(app.descendants(matching: .any)[Self.inlinePicker].exists, "no Internal control without the gate (screen \(step))")
            attach(app, "gateOff-root-\(step)")
            let before = app.screenshot().pngRepresentation
            app.swipeUp(velocity: 900)
            pause(0.8)
            if app.screenshot().pngRepresentation == before { break }
            step += 1
        }
        app.terminate()

        let deep = launch("light", gated: false, extra: ["-cmux-mobile-settings-page", "internalSettings"])
        XCTAssertTrue(deep.navigationBars["Settings"].waitForExistence(timeout: 30), "the route lands on Settings")
        pause(1.5)
        XCTAssertFalse(deep.navigationBars["Internal"].exists, "the route opens no Internal page without the gate")
        for choice in Self.choices { XCTAssertFalse(deep.buttons[choice].exists, "no \(choice) without the gate") }
        attach(deep, "gateOff-route")
        deep.terminate()
    }

    @MainActor func testInternalAX5() {
        for look in ["light", "dark"] {
            let app = launch(look, gated: true, extra: Self.ax5)
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "\(look) AX5: Settings root")
            pause(1.5)
            let row = app.descendants(matching: .any)[Self.row].firstMatch
            _ = scroll(app, toAny: [row, app.descendants(matching: .any)[Self.inlinePicker].firstMatch])
            attach(app, "ax5-\(look)-root")
            XCTAssertTrue(row.exists && row.isHittable, "\(look) AX5: the Internal row")
            app.terminate()

            let page = launch(look, gated: true, extra: Self.ax5 + ["-cmux-mobile-settings-page", "internalSettings"])
            XCTAssertTrue(page.navigationBars["Internal"].waitForExistence(timeout: 30), "\(look) AX5: the Internal page\n\(page.debugDescription)")
            pause(1.5)
            scrollThrough(page, "ax5-\(look)-page")
            page.terminate()
        }
    }

    // MARK: Flow

    @MainActor private func rowOpensPage(_ look: String) {
        let app = launch(look, gated: true)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "\(look): Settings root\n\(app.debugDescription)")
        pause(1.5)
        attach(app, "\(look)-root-top")

        // Root Settings: one Internal row, no Internal control inline. The scroll stops at whichever
        // shows first, so the frame shows what root Settings has there (before: the inline picker).
        let row = app.descendants(matching: .any)[Self.row].firstMatch
        let inline = app.descendants(matching: .any)[Self.inlinePicker].firstMatch
        _ = scroll(app, toAny: [row, inline])
        attach(app, "\(look)-root-row")
        XCTAssertTrue(row.exists && row.isHittable, "\(look): root Settings has the Internal row\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)[Self.inlinePicker].exists, "\(look): no inline Internal picker on root Settings")
        for choice in Self.choices {
            XCTAssertFalse(app.buttons[choice].exists, "\(look): \(choice) is on the Internal page, not root Settings")
        }
        guard row.exists else { app.terminate(); return }

        // The row opens the Internal page with its controls.
        row.tap()
        XCTAssertTrue(app.navigationBars["Internal"].waitForExistence(timeout: 10), "\(look): the row opens the Internal page")
        pause(1)
        let buttons = Self.choices.map { app.buttons[$0] }
        for (id, button) in zip(Self.choices, buttons) {
            XCTAssertTrue(button.waitForExistence(timeout: 5), "\(look): the page has \(id)\n\(app.debugDescription)")
        }
        let footer = app.staticTexts["settings.internal.footer"]
        XCTAssertTrue(footer.exists, "\(look): the page's footer")
        attach(app, "\(look)-page")
        guard buttons.allSatisfy(\.exists) else { app.terminate(); return }
        XCTAssertEqual(buttons.filter(\.isSelected).count, 1, "\(look): one choice is checked")

        // Pick the other choice: it is checked, and the footer says it applies at the next launch.
        let start = buttons.firstIndex(where: \.isSelected) ?? 0
        let other = buttons[1 - start]
        other.tap()
        pause(0.8)
        XCTAssertTrue(other.isSelected, "\(look): the picked choice is checked")
        XCTAssertFalse(buttons[start].isSelected, "\(look): only one choice is checked")
        XCTAssertTrue(footer.label.contains("reopen"), "\(look): a changed choice waits for the next launch (footer: \(footer.label))")
        attach(app, "\(look)-page-changed")

        // Back to the launch's choice: nothing waits any more.
        buttons[start].tap()
        pause(0.8)
        XCTAssertTrue(buttons[start].isSelected, "\(look): the first choice is checked again")
        XCTAssertFalse(footer.label.contains("reopen"), "\(look): nothing waits after picking the launch's choice again (footer: \(footer.label))")
        attach(app, "\(look)-page-restored")

        // Back to root Settings.
        app.navigationBars["Internal"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "\(look): back to Settings")
        app.terminate()
    }

    // MARK: Helpers

    @MainActor private func launch(_ look: String, gated: Bool, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if gated { app.launchEnvironment["CMUX_MOBILE_INTERNAL_SETTINGS"] = "1" }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", look]
        app.launchArguments += extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Swipes up until the element is on screen and hittable (at most 10 screens).
    @MainActor private func scroll(_ app: XCUIApplication, to element: XCUIElement) -> Bool {
        scroll(app, toAny: [element])
    }

    /// Swipes up until one of the elements is on screen and hittable (at most 10 screens).
    @MainActor private func scroll(_ app: XCUIApplication, toAny elements: [XCUIElement]) -> Bool {
        for _ in 0..<10 {
            if elements.contains(where: { $0.exists && $0.isHittable }) { return true }
            app.swipeUp(velocity: 600)
            pause(0.6)
        }
        return elements.contains(where: { $0.exists && $0.isHittable })
    }

    /// One frame per screen, swiping up until the page stops moving (at most 6 screens).
    @MainActor private func scrollThrough(_ app: XCUIApplication, _ name: String) {
        var last = app.screenshot().pngRepresentation
        attach(app, "\(name)-0")
        for index in 1...6 {
            app.swipeUp(velocity: 900)
            pause(1)
            let now = app.screenshot().pngRepresentation
            if now == last { break }
            last = now
            attach(app, "\(name)-\(index)")
        }
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "internal-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
