import XCTest

/// The Mac's archived workspaces and workspaces pinned inside their group, drawn by the phone and
/// changed from it (verify/parity-mac/2026-12-18-workspaces-archive-and-pin-in-group.md). Mock mode
/// with the Mac Studio's groups (`CMUX_MOBILE_MOCK_GROUPS=1`) and its marks
/// (`CMUX_MOBILE_MOCK_ARCHIVE_PIN=1`): in Ship, cmux-next-ios pinned in the group and listed first,
/// cmux.com, then fleet archived and last; Docs archived as a group.
///
/// Before the fix the phone dropped the sidebar document's marks: no row said pinned or archived,
/// none drew dimmed or with a pin, and the menus offered no Archive. Each step saves a frame
/// (`archive-pin-LOOK-N-STATE`) for the PR and the report.
final class ArchivePinInGroupUITests: XCTestCase {
    private static let ship = "workspace.group.grp_mock_ship"
    private static let docs = "workspace.group.grp_mock_docs"

    @MainActor func testArchiveAndPinInGroupLight() { check(appearance: "light") }

    @MainActor func testArchiveAndPinInGroupDark() { check(appearance: "dark") }

    @MainActor
    private func launch(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_ARCHIVE_PIN"] = "1"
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
        let pinned = row(app, "ws-ios"), web = row(app, "ws-web"), archived = row(app, "ws-infra")
        XCTAssertTrue(pinned.waitForExistence(timeout: 30), "Ship's rows are listed.\n\(app.debugDescription)")

        // The Mac's marks: the member pinned in its group says so and stays in Ship, ahead of
        // cmux.com; the archived one says so and is last.
        expectLabel(pinned, contains: "pinned", "cmux-next-ios is pinned inside Ship")
        expectLabel(archived, contains: "archived", "fleet is archived")
        XCTAssertFalse(web.label.contains("pinned") || web.label.contains("archived"), "cmux.com has no mark: \(web.label)")
        XCTAssertLessThan(pinned.frame.minY, web.frame.minY, "the pinned member lists first in its group")
        XCTAssertLessThan(web.frame.minY, archived.frame.minY, "the archived member lists last in its group")
        // A pin inside a group lists in Pinned, as the Mac's `workspace list --pinned` lists it
        // (2026-12-19-pinned-matches-mac-pinned-list.md), with its pin mark.
        XCTAssertTrue(app.staticTexts["Pinned"].exists, "a pin inside a group lists in Pinned")
        let docs = header(app, Self.docs)
        XCTAssertTrue(docs.waitForExistence(timeout: 10))
        XCTAssertTrue(docs.label.contains("archived"), "Docs is archived as a group: \(docs.label)")
        tap(docs)
        expectLabel(row(app, "ws-design"), contains: "archived", "Docs' rows draw archived")
        pause(1.5, "start")
        shot(app, "archive-pin-\(appearance)-1-marks")

        // Archive from the phone: the row draws archived at once (the Mac's echo moves it last).
        choose(app, on: web, "Archive Workspace")
        expectLabel(web, contains: "archived", "Archive Workspace archives cmux.com")
        pause(1, "archived")
        shot(app, "archive-pin-\(appearance)-2-archived")
        choose(app, on: web, "Unarchive Workspace")
        expectLabel(web, lacks: "archived", "Unarchive Workspace brings it back")

        // Unpin and pin again inside the group: the row goes back into Ship, then to Pinned again.
        choose(app, on: pinned, "Unpin Workspace")
        expectLabel(pinned, lacks: "pinned", "Unpin Workspace clears the pin inside the group")
        pause(1, "unpinned")
        shot(app, "archive-pin-\(appearance)-3-unpinned")
        choose(app, on: pinned, "Pin Workspace")
        expectLabel(pinned, contains: "pinned", "Pin Workspace pins it inside Ship again")
        XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 5), "a member pinned from the phone lists in Pinned at once")
        pause(1.5, "end")
        shot(app, "archive-pin-\(appearance)-4-pinned-again")
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons.matching(identifier: "workspace.row.\(id)").firstMatch
    }

    @MainActor
    private func header(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element)")
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// The row's long-press menu, then `title`.
    @MainActor
    private func choose(_ app: XCUIApplication, on row: XCUIElement, _ title: String) {
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(row)")
        row.press(forDuration: 1.0)
        let item = app.buttons[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the row menu offers \(title)\n\(app.debugDescription)")
        item.tap()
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
        let deadline = Date().addingTimeInterval(4)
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
