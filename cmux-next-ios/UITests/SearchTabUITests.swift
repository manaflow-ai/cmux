import XCTest

/// The tab bar's Search tab (`Tab(role: .search)`, iOS 26: apart from the other tabs, at the bar's
/// trailing end). A tap on it puts the cursor in its field with the keyboard up; a query lists
/// every Mac's matching workspaces (the mock Macs: "cmux" matches on the online Mac Studio and on
/// the offline MacBook Pro's `cmux-fork` branch), an agent chat's task says why its workspace
/// matched, and a query with no match says so. A result opens on Workspaces; going back to Search
/// finds the same query. Each step is captured in light and in dark (attachments `search-<step>-<appearance>`).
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
        sleep(1)
        attach(app, "search-bar-\(name)")

        // A tap: the field has focus and the keyboard is up; the suggestions show.
        search.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the search field")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up with the tab")
        XCTAssertTrue((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false, "the field has focus")
        XCTAssertTrue(app.staticTexts["Recent"].waitForExistence(timeout: 10) || app.staticTexts["RECENT"].exists,
                      "recent workspaces under an empty field")
        sleep(1)
        attach(app, "search-empty-keyboard-\(name)")

        // Results across Macs, the offline Mac's last.
        field.typeText("cmux")
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].waitForExistence(timeout: 10), "cmux on the Mac Studio")
        XCTAssertTrue(app.buttons["search.row.ws-zed"].waitForExistence(timeout: 10), "zed on the offline MacBook Pro (branch cmux-fork)")
        XCTAssertFalse(app.buttons["search.row.ws-blog"].exists, "blog does not match")
        sleep(1)
        attach(app, "search-results-keyboard-\(name)")

        // A waiting agent's task found the row: its status line shows the task, once.
        field.clearAndType("transport")
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].label.contains("Refactor transport layer"), "the row says why it matched")
        sleep(1)
        attach(app, "search-chat-match-\(name)")

        // No match.
        field.clearAndType("zzqx")
        XCTAssertTrue(app.otherElements["search.empty.noResults"].waitForExistence(timeout: 10)
                      || app.staticTexts["No Results for “zzqx”"].exists, "no results")
        sleep(1)
        attach(app, "search-no-results-\(name)")

        // Return dismisses the keyboard and keeps the results.
        field.clearAndType("cmux")
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].waitForExistence(timeout: 10))
        app.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Return puts the keyboard away")
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].exists, "results stay")
        sleep(1)
        attach(app, "search-results-no-keyboard-\(name)")

        // A result opens its workspace, on the Workspaces tab: the search gives way to its page (a
        // workspace's page hides the bar).
        app.buttons["search.row.ws-cmux"].tap()
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].waitForNonExistence(timeout: 10), "the workspace opens")
        sleep(2)
        attach(app, "search-opened-\(name)")
        let back = app.navigationBars.buttons["BackButton"].exists ? app.navigationBars.buttons["BackButton"] : app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "a way back from the workspace\n\(app.debugDescription)")
        back.tap()
        XCTAssertTrue(bar.buttons["Workspaces"].waitForSelection(timeout: 10), "back on the Workspaces list")

        // Back to Search: the query is still there.
        app.searchTab.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, "cmux", "the query stays")
        XCTAssertTrue(app.buttons["search.row.ws-cmux"].waitForExistence(timeout: 10))
        sleep(1)
        attach(app, "search-return-\(name)")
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

    func waitForSelection(timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "isSelected == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }
}
