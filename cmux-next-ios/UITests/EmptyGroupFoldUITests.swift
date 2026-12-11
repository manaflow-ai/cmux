import XCTest

/// A Mac workspace group with no workspace in it folds and opens on a tap, as every other group does
/// (Aziz, 2026-12-04: "i should be able to open / close empty groups as well, they don't function
/// atm"). Mock mode with the Mac Studio's groups (`CMUX_MOBILE_MOCK_GROUPS=1`: "Ship" open with three
/// rows, "Docs" folded with two) and two groups it lists with no row (`CMUX_MOBILE_MOCK_EMPTY_GROUPS=1`:
/// "Later" open, "Archive" folded), drawn after Docs, and a Mac that keeps sending rows
/// (`CMUX_MOBILE_MOCK_GROUPS_TICK=1`).
///
/// Before the fix a tap on an empty group's header returned at once (`guard header.count > 0`, kept
/// from when a fold went to the Mac through one of the group's rows), and even past that guard the
/// phone's fold of a group with no row changed no row, so nothing redrew: the chevron never turned.
///
/// Each step saves a frame (`empty-groups-LOOK-N-STATE`) for the PR and the report.
final class EmptyGroupFoldUITests: XCTestCase {
    private static let later = "workspace.group.grp_mock_later"
    private static let archive = "workspace.group.grp_mock_archive"
    private static let ship = "workspace.group.grp_mock_ship"
    private static let shipRows = ["ws-web", "ws-ios", "ws-infra"]
    private static let open = "Expanded"
    private static let folded = "Collapsed, 0 workspaces"

    @MainActor func testEmptyGroupsFoldAndOpenLight() { checkFoldAndOpen(appearance: "light") }

    @MainActor func testEmptyGroupsFoldAndOpenDark() { checkFoldAndOpen(appearance: "dark") }

    @MainActor func testEmptyGroupFoldSurvivesARelaunchLight() { checkRelaunch(appearance: "light") }

    @MainActor func testEmptyGroupFoldSurvivesARelaunchDark() { checkRelaunch(appearance: "dark") }

    /// The mock app with the empty groups; `fresh` starts from no saved folds (the Mac's: Later
    /// open, Archive folded).
    @MainActor
    private func launch(appearance: String, fresh: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_EMPTY_GROUPS"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS_TICK"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance]
        // No saved folds for this launch (`WorkspaceGroupFolds.freshArgument` forgets what earlier
        // tests saved; the launch still saves its own taps for the next one).
        if fresh { app.launchArguments.append("-cmux-mobile-fresh-group-folds") }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func checkFoldAndOpen(appearance: String) {
        let app = launch(appearance: appearance)
        defer { app.terminate() }
        XCTAssertTrue(header(app, Self.later).waitForExistence(timeout: 30), "The empty group Later is listed.\n\(app.debugDescription)")
        XCTAssertTrue(header(app, Self.archive).waitForExistence(timeout: 10), "The empty group Archive is listed.\n\(app.debugDescription)")
        expectValue(app, Self.later, Self.open, "Later starts open (the Mac's fold)")
        expectValue(app, Self.archive, Self.folded, "Archive starts folded (the Mac's fold)")
        expect(app, Self.shipRows, shown: true, "Ship starts open")
        pause(1.5, "start")
        shot(app, "empty-groups-\(appearance)-1-start")

        // Later (open, empty) folds and opens.
        tap(header(app, Self.later))
        expectValue(app, Self.later, Self.folded, "a tap folds the empty group Later")
        pause(1, "later folded")
        shot(app, "empty-groups-\(appearance)-2-later-folded")
        tap(header(app, Self.later))
        expectValue(app, Self.later, Self.open, "a second tap opens Later again")
        pause(1, "later open")
        shot(app, "empty-groups-\(appearance)-3-later-open")

        // Archive (folded, empty) opens and folds.
        tap(header(app, Self.archive))
        expectValue(app, Self.archive, Self.open, "a tap opens the empty group Archive")
        pause(1, "archive open")
        shot(app, "empty-groups-\(appearance)-4-archive-open")
        // The Mac's live updates (a loose row's new title every second) leave the folds alone.
        pause(2.5, "live updates")
        expectValue(app, Self.archive, Self.open, "Archive stays open through the Mac's live updates")
        expectValue(app, Self.later, Self.open, "Later stays open through the Mac's live updates")
        tap(header(app, Self.archive))
        expectValue(app, Self.archive, Self.folded, "a second tap folds Archive again")
        pause(1, "archive folded")
        shot(app, "empty-groups-\(appearance)-5-archive-folded")

        // A group with rows is unchanged: Ship folds its rows and opens them again.
        tap(header(app, Self.ship))
        expect(app, Self.shipRows, shown: false, "a tap on Ship folds its rows")
        expectValue(app, Self.ship, "Collapsed, 3 workspaces", "Ship's header says it is folded")
        pause(1, "ship folded")
        shot(app, "empty-groups-\(appearance)-6-ship-folded")
        tap(header(app, Self.ship))
        expect(app, Self.shipRows, shown: true, "a second tap opens Ship's rows")
        expectValue(app, Self.ship, Self.open, "Ship's header says it is open")
        expectValue(app, Self.later, Self.open, "Later is still open")
        expectValue(app, Self.archive, Self.folded, "Archive is still folded")
        pause(1.5, "end")
        shot(app, "empty-groups-\(appearance)-7-ship-open")
    }

    /// Fold Later and open Archive, quit, launch again: both empty groups show the phone's folds,
    /// not the Mac's.
    @MainActor
    private func checkRelaunch(appearance: String) {
        let app = launch(appearance: appearance)
        XCTAssertTrue(header(app, Self.later).waitForExistence(timeout: 30), "The empty group Later is listed.\n\(app.debugDescription)")
        tap(header(app, Self.later))
        expectValue(app, Self.later, Self.folded, "a tap folds Later")
        tap(header(app, Self.archive))
        expectValue(app, Self.archive, Self.open, "a tap opens Archive")
        pause(1.5, "before the relaunch")
        shot(app, "empty-groups-\(appearance)-8-before-relaunch")
        app.terminate()

        let again = launch(appearance: appearance, fresh: false)
        defer { again.terminate() }
        XCTAssertTrue(header(again, Self.later).waitForExistence(timeout: 30), "The empty group Later is listed.\n\(again.debugDescription)")
        expectValue(again, Self.later, Self.folded, "Later is still folded after the relaunch")
        expectValue(again, Self.archive, Self.open, "Archive is still open after the relaunch")
        pause(1.5, "after the relaunch")
        shot(again, "empty-groups-\(appearance)-9-after-relaunch")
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

    /// The header's spoken state (GroupHeaderLabel's value: "Expanded", or "Collapsed, N
    /// workspaces"). An empty group has no rows to look for, so this is the check: it must be there.
    @MainActor
    private func expectValue(_ app: XCUIApplication, _ id: String, _ expected: String, _ message: String) {
        let element = header(app, id)
        let deadline = Date().addingTimeInterval(4)
        while (element.value as? String) != expected, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(element.value as? String, expected, "\(message)\n\(app.debugDescription)")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Holds the screen for the recording (and lets the mock Mac's ticks arrive).
    @MainActor
    private func pause(_ seconds: TimeInterval, _ label: String) {
        _ = XCUIApplication().buttons["never.there.\(label)"].waitForExistence(timeout: seconds)
    }
}
