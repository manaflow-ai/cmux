import XCTest

/// The Workspaces list lets go of its minute clock when another tab is picked, and takes it back
/// on return: a list nobody sees must not rebuild its rows on each minute mark. The kit's
/// WorkspacesMinuteTickTests counts the rebuilds, in a process with no window scene; this is the
/// app itself, on every iOS the app runs on. Read from the shell's probe (`listclock=`).
final class WorkspacesListClockUITests: XCTestCase {
    @MainActor
    func testTheListLetsGoOfItsClockUnderAnotherTab() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.shellTab("Workspaces").waitForExistence(timeout: 30), "the tab bar")
        expect(app, listClock: 1, "on Workspaces at launch")
        for tab in ["Settings", "Chief"] {
            app.shellTab(tab).tap()
            expect(app, listClock: 0, "under \(tab)")
            app.shellTab("Workspaces").tap()
            expect(app, listClock: 1, "back from \(tab)")
        }
    }

    /// Waits up to 10 s for the probe to say so.
    @MainActor
    private func expect(_ app: XCUIApplication, listClock value: Int, _ place: String) {
        let probe = app.staticTexts["shell.tabbar.probe"].firstMatch
        let said = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "listclock=\(value)"), object: probe)
        let result = XCTWaiter().wait(for: [said], timeout: 10)
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_LIST_CLOCK \(place): \(state)")
        XCTAssertEqual(result, .completed, "\(place): the list's clock is not \(value): \(state)")
    }
}
