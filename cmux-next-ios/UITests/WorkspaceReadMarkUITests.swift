import XCTest

/// Aziz, 2026-12-19: "On iOS, I only see Mark Workspace as Read in the options of a workspace row
/// when I should be seeing Mark Workspace as Unread. It happens quite often. Also, Mark Workspace as
/// Unread should be near Archive and Pin rather than in Options, since it's a primary action."
///
/// Mock mode: fleet (`ws-infra`) is unread on its Mac (its row shows Done). Opening it on the phone
/// shows it read while the Mac still counts it unread. Before the fix the row's menu kept Mark as
/// Read / Unread in Options and offered Mark Workspace as Read there (the Mac's flag), and the
/// swipe had no read mark. Now the row's menu offers Mark Workspace as Unread beside Pin and
/// Archive, and the trailing swipe offers Unread / Read beside Close. Each step saves a frame
/// (`read-mark-LOOK-N-STATE`) for the PR.
final class WorkspaceReadMarkUITests: XCTestCase {
    private static let fleet = "ws-infra"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testReadMarkFollowsTheRowLight() { check(appearance: "light") }

    @MainActor func testReadMarkFollowsTheRowDark() { check(appearance: "dark") }

    @MainActor
    private func launch(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func check(appearance: String) {
        let app = launch(appearance: appearance)
        defer { app.terminate() }
        let row = app.buttons.matching(identifier: "workspace.row.\(Self.fleet)").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "fleet is listed\n\(app.debugDescription)")
        expectLabel(row, contains: "Done", "fleet starts unread on its Mac")

        // Read it on the phone: open it, then come back to the list.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        goBack(app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "back on Workspaces\n\(app.debugDescription)")
        expectLabel(row, lacks: "Done", "opening fleet on the phone reads it")
        pause(1, "read")
        shot(app, "read-mark-\(appearance)-1-read")

        // The row's menu: Mark Workspace as Unread at the top level, beside Pin and Archive, never
        // Mark as Read and never inside Options.
        row.press(forDuration: 1.0)
        let markUnread = app.buttons["Mark Workspace as Unread"].firstMatch
        XCTAssertTrue(markUnread.waitForExistence(timeout: 5), "the row menu offers Mark Workspace as Unread at its top level\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Mark Workspace as Read"].exists, "a row that shows read never offers Mark Workspace as Read")
        let pin = app.buttons.matching(NSPredicate(format: "label IN %@", ["Pin Workspace", "Unpin Workspace"])).firstMatch
        XCTAssertTrue(pin.exists, "Pin Workspace sits in the same top-level section\n\(app.debugDescription)")
        XCTAssertLessThan(pin.frame.minY, markUnread.frame.minY, "Mark as Unread follows Pin")
        XCTAssertLessThan(markUnread.frame.minY - pin.frame.minY, pin.frame.height * 1.6, "Mark as Unread sits right under Pin")
        pause(0.8, "menu")
        shot(app, "read-mark-\(appearance)-2-menu")
        markUnread.tap()
        expectLabel(row, contains: "Done", "Mark Workspace as Unread shows the row unread")
        pause(1, "unread")
        shot(app, "read-mark-\(appearance)-3-unread")

        // The trailing swipe: Read beside Close and Rename.
        row.swipeLeft()
        let read = app.buttons["Read"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 5), "the swipe offers Read on an unread row\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Close"].exists && app.buttons["Rename"].exists, "Close and Rename stay in the swipe")
        pause(0.8, "swipe-read")
        shot(app, "read-mark-\(appearance)-4-swipe-read")
        read.tap()
        expectLabel(row, lacks: "Done", "the swipe's Read reads it")

        row.swipeLeft()
        let unread = app.buttons["Unread"].firstMatch
        XCTAssertTrue(unread.waitForExistence(timeout: 5), "the swipe offers Unread on a read row\n\(app.debugDescription)")
        pause(0.8, "swipe-unread")
        shot(app, "read-mark-\(appearance)-5-swipe-unread")
        unread.tap()
        expectLabel(row, contains: "Done", "the swipe's Unread shows it unread")
    }

    /// The workspace's Back: the strip's (iOS 26), the top bar's own (`Back`), or the navigation bar's.
    @MainActor
    private func goBack(_ app: XCUIApplication) {
        let stripBack = app.buttons["workspace.back"].firstMatch
        if stripBack.waitForExistence(timeout: 10) {
            stripBack.tap()
            return
        }
        let labeled = app.buttons.matching(NSPredicate(format: "label == 'Back'")).firstMatch
        if labeled.exists {
            labeled.tap()
            return
        }
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "a Back on the workspace\n\(app.debugDescription)")
        back.tap()
    }

    @MainActor
    private func expectLabel(_ element: XCUIElement, contains word: String, _ message: String) {
        waitLabel(element, message) { $0.contains(word) }
    }

    @MainActor
    private func expectLabel(_ element: XCUIElement, lacks word: String, _ message: String) {
        waitLabel(element, message) { !$0.contains(word) }
    }

    @MainActor
    private func waitLabel(_ element: XCUIElement, _ message: String, _ ok: (String) -> Bool) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(message): \(element)")
        let deadline = Date().addingTimeInterval(5)
        while !ok(element.label), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertTrue(ok(element.label), "\(message): \(element.label)")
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
