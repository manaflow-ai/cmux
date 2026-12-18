import XCTest

/// The tab bar's Search tab (a `UISearchTab`, iOS 26: apart from the other tabs, at the bar's
/// trailing end) is a shortcut to the Workspaces list's search, not a page of its own. From another
/// tab a tap selects Workspaces and opens its search field (the Search item itself is never selected) with the keyboard up; on Workspaces it
/// stays there and opens the field. The list filters as it always has ("cmux" keeps ws-cmux, not
/// ws-blog), a query with no match says so, Return puts the keyboard away, Cancel ends the search.
/// Each step is captured in light and in dark (attachments `search-<step>-<appearance>`).
final class SearchTabUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testSearchTabLight() throws { try searchTab(.light) }
    @MainActor func testSearchTabDark() throws { try searchTab(.dark) }

    @MainActor
    private func searchTab(_ appearance: XCUIDevice.Appearance) throws {
        let name = appearance == .dark ? "dark" : "light"
        let app = launch(appearance: appearance)
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the shell's tab bar shows")
        let search = app.searchTab
        XCTAssertTrue(search.waitForExistence(timeout: 10), "a Search tab in the bar")
        // Apart, at the trailing end: right of every other tab.
        for title in ["Chief", "Workspaces", "Settings"] {
            XCTAssertGreaterThan(search.frame.minX, bar.buttons[title].frame.maxX, "Search right of \(title)")
        }
        // Apart, not one more tab: inline tab buttons abut each other (iOS 27 lays Search inline
        // unless it is the bar's prominent tab).
        XCTAssertGreaterThan(search.frame.minX - bar.buttons["Settings"].frame.maxX, 8, "Search apart from the tabs")
        sleep(1)
        attach(app, "search-bar-\(name)")

        // From Chief: a tap selects Workspaces (not a Search page) with its field focused.
        search.tap()
        XCTAssertTrue(bar.buttons["Workspaces"].waitForSelection(timeout: 10), "Search opens on Workspaces")
        XCTAssertFalse(app.searchTab.isSelected, "Search is a button: never the selected tab")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the Workspaces search field")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        XCTAssertTrue(field.hasFocus, "the field has focus")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-cmux"].waitForExistence(timeout: 30), "the list's rows under the field")
        sleep(1)
        attach(app, "search-empty-keyboard-\(name)")

        // The list filters.
        field.typeText("cmux")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-cmux"].waitForExistence(timeout: 10), "cmux matches")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-blog"].waitForNonExistence(timeout: 10), "blog does not")
        sleep(1)
        attach(app, "search-results-keyboard-\(name)")

        // No match.
        field.clearAndType("zzqx")
        XCTAssertTrue(app.staticTexts["No Results for “zzqx”"].waitForExistence(timeout: 10)
                      || app.staticTexts["No Results"].exists, "no results\n\(app.debugDescription)")
        sleep(1)
        attach(app, "search-no-results-\(name)")

        // Return puts the keyboard away and keeps the results.
        field.clearAndType("cmux")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-cmux"].waitForExistence(timeout: 10))
        app.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Return puts the keyboard away")
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-cmux"].exists, "results stay")
        sleep(1)
        attach(app, "search-results-no-keyboard-\(name)")

        // Cancel ends the search: every row again.
        // iOS 26 draws Cancel as an ✕ beside the field (no "Cancel" title): the bar's button right of it.
        let fieldFrame = app.searchFields.firstMatch.frame
        let cancel = app.navigationBars.buttons.allElementsBoundByIndex.first { $0.frame.minX >= fieldFrame.maxX && abs($0.frame.midY - fieldFrame.midY) < 20 }
        XCTAssertNotNil(cancel, "a Cancel (✕) beside the field\n\(app.debugDescription)")
        cancel?.tap()
        XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-blog"].waitForExistence(timeout: 10), "every row after Cancel")
        XCTAssertTrue(bar.buttons["Workspaces"].isSelected, "still on Workspaces")
        sleep(1)
        attach(app, "search-cancelled-\(name)")

        // Already on Workspaces: Search keeps the tab and opens the field again.
        app.searchTab.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up again")
        XCTAssertTrue(app.searchFields.firstMatch.hasFocus, "the field has focus again")
        XCTAssertTrue(bar.buttons["Workspaces"].isSelected, "Workspaces stays selected")
        XCTAssertFalse(app.searchTab.isSelected, "Search is never the selected tab")
        sleep(1)
        attach(app, "search-on-workspaces-\(name)")
    }

    // MARK: Helpers

    @MainActor
    private func launch(appearance: XCUIDevice.Appearance) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", appearance == .dark ? "dark" : "light",
                                "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore"]
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension XCUIApplication {
    /// The Search tab: a button in the bar, or (drawn apart at its trailing end) a radio button.
    var searchTab: XCUIElement {
        let types = [XCUIElement.ElementType.button, .radioButton].map(\.rawValue)
        return descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Search' AND elementType IN %@", types)).firstMatch
    }
}

private extension XCUIElement {
    /// Selects the field's text and types over it.
    func clearAndType(_ text: String) {
        let current = (value as? String) ?? ""
        if !current.isEmpty, current != placeholderValue {
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        typeText(text)
    }

    var hasFocus: Bool { (value(forKey: "hasKeyboardFocus") as? Bool) ?? false }

    func waitForSelection(timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "isSelected == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }
}
