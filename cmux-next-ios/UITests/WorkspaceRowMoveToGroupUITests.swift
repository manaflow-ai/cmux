import XCTest

/// A Workspaces row's long-press menu moves the workspace into one of its Mac's groups and out of it
/// (Aziz, 2026-12-19: "also workspace rows should have the option to move to a workspace group via
/// context menu"), with the tab grid's More rows: Move to Group… ▸ (the Mac's groups, then Move
/// Workspace to New Group) and, on a row in a group, Remove from Group, right after Pin, Mark as
/// Read / Unread and Archive. Mock mode with the Mac Studio's groups (`CMUX_MOBILE_MOCK_GROUPS=1`,
/// `CMUX_MOBILE_MOCK_EMPTY_GROUPS=1`): Docs (folded) holds design system and blog, right above
/// release 0.64, which is in no group.
///
/// Before, the row had them only two levels down, in a Group folder below Appearance.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=WorkspaceRowMoveToGroupUITests --artifact artifacts/ios-sim/evidence.zip
final class WorkspaceRowMoveToGroupUITests: XCTestCase {
    private static let docsID = "workspace.group.grp_mock_docs"
    private static let moveWords = ["Move to Group…", "Move Workspace to Group"]
    private static let removeWords = ["Remove from Group", "Remove Workspace from Group"]

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testMoveToGroupAndRemoveFromGroupLight() { check(appearance: "light") }

    @MainActor func testMoveToGroupAndRemoveFromGroupDark() { check(appearance: "dark") }

    @MainActor
    private func launch(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = "1"
        // The groups the mock Mac lists (Ship, Docs, and the empty Later and Archive): Move to Group…'s choices.
        app.launchEnvironment["CMUX_MOBILE_MOCK_EMPTY_GROUPS"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance, "-cmux-mobile-fresh-group-folds"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func check(appearance: String) {
        let app = launch(appearance: appearance)
        defer { app.terminate() }
        let release = row(app, "ws-release")
        XCTAssertTrue(release.waitForExistence(timeout: 30), "release 0.64 is listed.\n\(app.debugDescription)")
        for _ in 0 ..< 3 where !release.isHittable { app.swipeUp() }
        XCTAssertTrue(docs(app).waitForExistence(timeout: 10), "Docs' header is listed.\n\(app.debugDescription)")
        expectValue(docs(app), "Collapsed, 2 workspaces")

        // The menu: Pin, Mark as Read / Unread and Archive first, then Move to Group… at the top
        // level, and Close Workspace still in the menu.
        release.press(forDuration: 1.0)
        let pin = menuRow(app, ["Pin Workspace", "Unpin Workspace"])
        XCTAssertTrue(pin.waitForExistence(timeout: 5), "the row menu\n\(app.debugDescription)")
        pause(1.5, "menu settles")
        shot(app, "row-move-to-group-\(appearance)-1-menu")
        let move = menuRow(app, Self.moveWords)
        XCTAssertTrue(move.exists, "the row menu offers Move to Group… at its top level\n\(app.debugDescription)")
        XCTAssertFalse(menuRow(app, Self.removeWords).exists, "a row in no group has no Remove from Group")
        let mark = menuRow(app, ["Mark as Read", "Mark as Unread", "Mark Workspace as Read", "Mark Workspace as Unread"])
        XCTAssertTrue(pin.exists && mark.exists, "Pin and the read mark in the menu\n\(app.debugDescription)")
        XCTAssertLessThan(pin.frame.minY, mark.frame.minY, "Pin, then the read mark")
        XCTAssertLessThan(mark.frame.minY, move.frame.minY, "the primary actions, then Move to Group…")
        XCTAssertTrue(app.buttons["Close Workspace"].exists, "Close Workspace in the menu\n\(app.debugDescription)")

        // The submenu: the Mac's groups, then Move Workspace to New Group.
        move.tap()
        XCTAssertTrue(app.buttons["Move Workspace to New Group"].firstMatch.waitForExistence(timeout: 5),
                      "the submenu's New Group row\n\(app.debugDescription)")
        XCTAssertTrue(choice(app, "Ship").exists, "Ship in the submenu\n\(app.debugDescription)")
        XCTAssertTrue(choice(app, "Docs").exists, "Docs in the submenu\n\(app.debugDescription)")
        pause(1.5, "submenu settles")
        shot(app, "row-move-to-group-\(appearance)-2-submenu")
        choice(app, "Docs").tap()

        // release 0.64 is in Docs now (the group right above it, folded): it goes from the list
        // into Docs, and Docs counts three.
        XCTAssertTrue(app.buttons["Move Workspace to New Group"].firstMatch.waitForNonExistence(timeout: 5), "the menu closes")
        XCTAssertTrue(release.waitForNonExistence(timeout: 5), "release 0.64 goes into folded Docs\n\(app.debugDescription)")
        expectValue(docs(app), "Collapsed, 3 workspaces")
        tap(docs(app))
        XCTAssertTrue(release.waitForExistence(timeout: 5), "release 0.64 opens with Docs\n\(app.debugDescription)")
        XCTAssertTrue(row(app, "ws-design").waitForExistence(timeout: 5), "Docs is open\n\(app.debugDescription)")
        XCTAssertLessThan(docs(app).frame.minY, release.frame.minY, "release 0.64 lists under Docs' header")
        pause(1, "moved")
        shot(app, "row-move-to-group-\(appearance)-3-moved")

        // Remove from Group, beside Move to Group…: release 0.64 leaves Docs.
        for _ in 0 ..< 3 where !release.isHittable { app.swipeUp() }
        release.press(forDuration: 1.0)
        let remove = menuRow(app, Self.removeWords)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "a row in a group offers Remove from Group\n\(app.debugDescription)")
        XCTAssertLessThan(menuRow(app, Self.moveWords).frame.minY, remove.frame.minY, "Move to Group…, then Remove from Group")
        XCTAssertTrue(app.buttons["Close Workspace"].exists, "Close Workspace in the menu\n\(app.debugDescription)")
        pause(1.5, "grouped menu settles")
        shot(app, "row-move-to-group-\(appearance)-4-grouped-menu")
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5), "the menu closes")
        pause(1, "removed")
        tap(docs(app))
        XCTAssertTrue(row(app, "ws-design").waitForNonExistence(timeout: 5), "Docs folds\n\(app.debugDescription)")
        XCTAssertTrue(release.waitForExistence(timeout: 5), "release 0.64 is out of Docs: folding Docs leaves it\n\(app.debugDescription)")
        expectValue(docs(app), "Collapsed, 2 workspaces")
        pause(1, "removed and folded")
        shot(app, "row-move-to-group-\(appearance)-5-removed")
    }

    /// A group in the open Move to Group… submenu (not the list's header of the same name).
    @MainActor
    private func choice(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND NOT (identifier BEGINSWITH 'workspace.')", name)).firstMatch
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons.matching(identifier: "workspace.row.\(id)").firstMatch
    }

    @MainActor
    private func docs(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: Self.docsID).firstMatch
    }

    /// A row of the open menu, by what it shows or what VoiceOver reads.
    @MainActor
    private func menuRow(_ app: XCUIApplication, _ words: [String]) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@", argumentArray: [words])).firstMatch
    }

    /// Taps the header's middle (a header near the floating tab bar reads as not hittable).
    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element)")
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// The header's spoken state, when the header element carries it: the rows are the check either way.
    @MainActor
    private func expectValue(_ header: XCUIElement, _ expected: String) {
        guard let value = header.value as? String, !value.isEmpty else { return }
        let deadline = Date().addingTimeInterval(3)
        while (header.value as? String) != expected, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(header.value as? String, expected)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval, _ label: String) {
        _ = XCUIApplication().buttons["never.there.\(label)"].waitForExistence(timeout: seconds)
    }
}
