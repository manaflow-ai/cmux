import XCTest

/// A Mac workspace group's header folds and opens its rows (Collapse / Expand Workspace Group), and
/// the fold holds while the Mac keeps sending its rows. Mock mode with two groups
/// (`CMUX_MOBILE_MOCK_GROUPS=1`: "Ship" open with cmux.com, cmux-next-ios and fleet; "Docs" folded
/// with design system and blog) and a live Mac that renames a loose row and a grouped row every
/// second (`CMUX_MOBILE_MOCK_GROUPS_TICK=1`).
///
/// Before the fix a tap changed the members' group in place, the Workspaces inbox swapped only the
/// member rows, and the header and its rows kept the group's old fold: the tap did nothing.
final class GroupCollapseUITests: XCTestCase {
    private static let ship = "workspace.group.grp_mock_ship"
    private static let docs = "workspace.group.grp_mock_docs"
    private static let shipRows = ["ws-web", "ws-ios", "ws-infra"]
    private static let docsRows = ["ws-design", "ws-blog"]

    @MainActor func testHeaderFoldsAndOpensItsRowsLight() { checkFoldAndOpen(appearance: "light") }

    @MainActor func testHeaderFoldsAndOpensItsRowsDark() { checkFoldAndOpen(appearance: "dark") }

    @MainActor
    private func checkFoldAndOpen(appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS_TICK"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()

        let ship = header(app, Self.ship)
        XCTAssertTrue(ship.waitForExistence(timeout: 30), "The Ship group's header is listed.\n\(app.debugDescription)")
        let docs = header(app, Self.docs)
        XCTAssertTrue(docs.waitForExistence(timeout: 10), "The Docs group's header is listed.")
        expect(app, Self.shipRows, shown: true, "Ship starts open")
        expect(app, Self.docsRows, shown: false, "Docs starts folded")
        expectValue(ship, "Expanded")
        expectValue(docs, "Collapsed, 2 workspaces")
        pause(1.5, "before")

        // Fold Ship: its rows slide out, the header says so.
        tap(ship)
        expect(app, Self.shipRows, shown: false, "a tap on Ship's header folds its rows")
        expectValue(header(app, Self.ship), "Collapsed, 3 workspaces")
        // The Mac keeps sending rows (a loose one and one of Ship's): the fold holds through them.
        // A row reads as one element (its title first in its label).
        let ticked = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@",
                                                       "workspace.row.ws-release", "release 0.64 · ")).firstMatch
        XCTAssertTrue(ticked.waitForExistence(timeout: 10), "The mock Mac's live updates arrive.\n\(app.debugDescription)")
        pause(3, "live updates while folded")
        expect(app, Self.shipRows, shown: false, "Ship stays folded through the Mac's live updates")

        // Open Ship again.
        tap(header(app, Self.ship))
        expect(app, Self.shipRows, shown: true, "a second tap opens Ship's rows")
        expectValue(header(app, Self.ship), "Expanded")
        pause(3, "live updates while open")
        expect(app, Self.shipRows, shown: true, "Ship stays open through the Mac's live updates")

        // Docs, folded at launch (the Mac's fold), opens and folds the same way.
        tap(header(app, Self.docs))
        expect(app, Self.docsRows, shown: true, "a tap on Docs' header opens its rows")
        pause(2, "docs open")
        expect(app, Self.docsRows, shown: true, "Docs stays open through the Mac's live updates")
        tap(header(app, Self.docs))
        expect(app, Self.docsRows, shown: false, "a second tap folds Docs")
        pause(1.5, "after")
    }

    @MainActor
    private func header(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Taps the header's middle (a header near the floating tab bar reads as not hittable).
    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "header \(element)")
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor
    private func expect(_ app: XCUIApplication, _ rows: [String], shown: Bool, _ message: String) {
        for id in rows {
            let row = app.buttons.matching(identifier: "workspace.row.\(id)").firstMatch
            let ok = shown ? row.waitForExistence(timeout: 5) : row.waitForNonExistence(timeout: 5)
            XCTAssertTrue(ok, "\(message): \(id) \(shown ? "missing" : "still shown")\n\(app.debugDescription)")
        }
    }

    /// The header's spoken state (GroupHeaderLabel's value), when the header element carries it:
    /// the rows above are the check either way.
    @MainActor
    private func expectValue(_ header: XCUIElement, _ expected: String) {
        guard let value = header.value as? String, !value.isEmpty else { return }
        let deadline = Date().addingTimeInterval(3)
        while (header.value as? String) != expected, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(header.value as? String, expected)
    }

    /// Holds the screen for the recording (and lets the mock Mac's ticks arrive).
    @MainActor
    private func pause(_ seconds: TimeInterval, _ label: String) {
        _ = XCUIApplication().buttons["never.there.\(label)"].waitForExistence(timeout: seconds)
    }
}
