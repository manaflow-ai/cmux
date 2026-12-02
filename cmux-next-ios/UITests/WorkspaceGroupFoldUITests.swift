import XCTest

/// Aziz, 2026-12-02: tapping a workspace group's header on the Workspaces list neither
/// collapsed nor expanded it. The tap folded the members in the store, but the list's inbox
/// patched those rows in place and kept the group its section draws (cmux#47342 compared only
/// group ids), so the header kept its chevron and the rows stayed. This drives the real header
/// taps over the mock groups (`CMUX_MOBILE_MOCK_GROUPS`: Frontend open with two workspaces,
/// Infra folded with one, Ideas with none) and checks both what the header says and which rows
/// show, after each tap, in light and dark, and with many groups.
final class WorkspaceGroupFoldUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(groups: String, dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = groups
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 3) { app.buttons["Manaflow"].tap() }
        XCTAssertTrue(app.collectionViews["workspaces.list"].waitForExistence(timeout: 40), "the Workspaces list\n\(app.debugDescription)")
        return app
    }

    private func header(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["workspace.group.\(id)"].firstMatch
    }

    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["workspace.row.\(id)"].firstMatch
    }

    /// Waits for the header to read `Collapsed…` / `Expanded` and for its rows to be shown or gone.
    @MainActor
    private func expectFold(_ app: XCUIApplication, group: String, rows: [String], collapsed: Bool, _ step: String) {
        let head = header(app, group)
        let value = collapsed ? "value BEGINSWITH 'Collapsed'" : "value == 'Expanded'"
        wait(head, value, step + ": the header reads \(collapsed ? "Collapsed" : "Expanded") (now '\(head.value ?? "nil")')")
        for id in rows {
            wait(row(app, id), collapsed ? "exists == false" : "exists == true",
                 step + ": row \(id) is \(collapsed ? "hidden" : "shown")")
        }
    }

    @MainActor
    private func wait(_ element: XCUIElement, _ predicate: String, _ message: String) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        if XCTWaiter().wait(for: [expectation], timeout: 8) != .completed {
            attach(XCUIApplication(), "FAIL-\(message)")
            XCTFail("\(message)\n\(XCUIApplication().debugDescription)")
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Collapse and expand an open group, expand and collapse a folded one; an empty group shows
    /// its header and a tap on it changes nothing.
    @MainActor
    private func foldsBothWays(dark: Bool) {
        let mode = dark ? "dark" : "light"
        let app = launch(groups: "1", dark: dark)
        defer { app.terminate() }
        let frontend = ["ws-grp-frontend-1", "ws-grp-frontend-2"], infra = ["ws-grp-infra-1"]

        XCTAssertTrue(header(app, "grp-frontend").waitForExistence(timeout: 20), "the Frontend header\n\(app.debugDescription)")
        expectFold(app, group: "grp-frontend", rows: frontend, collapsed: false, "\(mode) start")
        expectFold(app, group: "grp-infra", rows: infra, collapsed: true, "\(mode) start")
        XCTAssertTrue(header(app, "grp-ideas").exists, "the empty Ideas group shows its header")
        attach(app, "\(mode)-1-start-frontend-expanded-infra-collapsed-ideas-empty")

        header(app, "grp-frontend").tap()
        expectFold(app, group: "grp-frontend", rows: frontend, collapsed: true, "\(mode) tap Frontend")
        attach(app, "\(mode)-2-frontend-collapsed")

        header(app, "grp-frontend").tap()
        expectFold(app, group: "grp-frontend", rows: frontend, collapsed: false, "\(mode) tap Frontend again")
        attach(app, "\(mode)-3-frontend-expanded")

        header(app, "grp-infra").tap()
        expectFold(app, group: "grp-infra", rows: infra, collapsed: false, "\(mode) tap Infra")
        attach(app, "\(mode)-4-infra-expanded")

        header(app, "grp-infra").tap()
        expectFold(app, group: "grp-infra", rows: infra, collapsed: true, "\(mode) tap Infra again")
        attach(app, "\(mode)-5-infra-collapsed")

        // An empty group has nothing to fold: the tap leaves it as it was.
        let ideas = header(app, "grp-ideas")
        let before = ideas.value as? String
        ideas.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(ideas.value as? String, before, "a tap on the empty Ideas group changes nothing")
        attach(app, "\(mode)-6-empty-group-tapped")
    }

    @MainActor
    func testGroupHeaderTapCollapsesAndExpandsLight() { foldsBothWays(dark: false) }

    @MainActor
    func testGroupHeaderTapCollapsesAndExpandsDark() { foldsBothWays(dark: true) }

    /// Eleven groups, every other one folded: each tap folds or unfolds its own group only.
    @MainActor
    private func manyGroups(dark: Bool) {
        let mode = dark ? "dark" : "light"
        let app = launch(groups: "many", dark: dark)
        defer { app.terminate() }
        XCTAssertTrue(header(app, "grp-many-1").waitForExistence(timeout: 20), "Group 1's header\n\(app.debugDescription)")
        let one = ["ws-grp-many-1-1", "ws-grp-many-1-2"], two = ["ws-grp-many-2-1", "ws-grp-many-2-2"]
        expectFold(app, group: "grp-many-1", rows: one, collapsed: false, "\(mode) many start")
        expectFold(app, group: "grp-many-2", rows: two, collapsed: true, "\(mode) many start")
        attach(app, "\(mode)-many-1-start")

        header(app, "grp-many-1").tap()
        expectFold(app, group: "grp-many-1", rows: one, collapsed: true, "\(mode) many tap Group 1")
        expectFold(app, group: "grp-many-2", rows: two, collapsed: true, "\(mode) many: Group 2 untouched")
        attach(app, "\(mode)-many-2-group1-collapsed")

        header(app, "grp-many-2").tap()
        expectFold(app, group: "grp-many-2", rows: two, collapsed: false, "\(mode) many tap Group 2")
        expectFold(app, group: "grp-many-1", rows: one, collapsed: true, "\(mode) many: Group 1 untouched")
        attach(app, "\(mode)-many-3-group2-expanded")
    }

    @MainActor
    func testManyGroupsFoldOneAtATimeLight() { manyGroups(dark: false) }

    @MainActor
    func testManyGroupsFoldOneAtATimeDark() { manyGroups(dark: true) }
}
