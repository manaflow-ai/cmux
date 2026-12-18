import XCTest

/// The tab grid's More (the top-right ellipsis) has every action on the workspace as a whole
/// (Aziz, 2026-12-15: "the top-right ellipsis menu should have workspace-level actions (rename,
/// pin, move to group, close workspace, etc.)"; 2026-12-17: "the top right ellipsis should have
/// more things, all intra-workspace level actions in particular"), in four sections: New (the
/// grid's (+) options); Select Tabs; under the workspace's name Rename…, Appearance, Pin, Mark as
/// Read / Unread, Duplicate, Move to Group… and Copy Link (short, so no row wraps; VoiceOver reads
/// "Rename Workspace" and so on); Close All Tabs and Close Workspace last. Each row does what its
/// other entry point does: New opens a tab as (+), Select Tabs enters the grid's selection, Close
/// All Tabs asks first, Rename asks over the grid, Close asks then leaves for Workspaces.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=GridWorkspaceMenuUITests --artifact artifacts/ios-sim/evidence.zip
final class GridWorkspaceMenuUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    private func openGrid(appearance: String = "dark", workspace: String = "ws-cmux", environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance, "-cmuxMobile.settings.horizontalTabs", "<false/>"]
        app.launch()
        let row = app.buttons["workspace.row.\(workspace)"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the Workspaces list\n\(app.debugDescription)")
        // A row further down the list (the grouped fixture's order).
        for _ in 0 ..< 4 where !row.isHittable { app.swipeUp() }
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20), "the workspace's page\n\(app.debugDescription)")
        pause(1.0)
        tabs.tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 10), "the grid's More\n\(app.debugDescription)")
        pause(1.0)
        return app
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func openMore(_ app: XCUIApplication) {
        app.buttons["tabs.overview.more"].tap()
        XCTAssertTrue(app.buttons["Close All Tabs"].firstMatch.waitForExistence(timeout: 5), "More's menu\n\(app.debugDescription)")
        // The menu's glass has settled (a picture taken sooner showed it mid-way).
        pause(1.5)
    }

    /// A row of the workspace's section: what it shows, and what VoiceOver reads for it.
    private struct Row {
        let id: String
        let shown: [String]
        let spoken: [String]

        static let rename = Row(id: "workspace.rename", shown: ["Rename…"], spoken: ["Rename Workspace"])
        static let pin = Row(id: "workspace.pin", shown: ["Pin", "Unpin"], spoken: ["Pin Workspace", "Unpin Workspace"])
        static let group = Row(id: "workspace.group", shown: ["Move to Group…"], spoken: ["Move Workspace to Group"])
        static let ungroup = Row(id: "workspace.group.remove", shown: ["Remove from Group"], spoken: ["Remove Workspace from Group"])
        static let duplicate = Row(id: "workspace.duplicate", shown: ["Duplicate"], spoken: ["Duplicate Workspace"])
        static let newTab = Row(id: "workspace.newTab", shown: ["New", "New Tab"], spoken: ["New", "New Tab"])
        static let selectTabs = Row(id: "workspace.selectTabs", shown: ["Select Tabs"], spoken: ["Select Tabs"])
        static let appearance = Row(id: "workspace.appearance", shown: ["Appearance"], spoken: ["Appearance"])
        static let unread = Row(id: "workspace.unread", shown: ["Mark as Read", "Mark as Unread"],
                                spoken: ["Mark Workspace as Read", "Mark Workspace as Unread"])
        static let copyLink = Row(id: "workspace.copyLink", shown: ["Copy Link"], spoken: ["Copy Workspace Link"])
        static let closeAll = Row(id: "workspace.closeAllTabs", shown: ["Close All Tabs"], spoken: ["Close All Tabs"])
        static let close = Row(id: "workspace.close", shown: ["Close Workspace"], spoken: ["Close Workspace"])
    }

    /// The menu's row: by its id where the system's menu carries it, else by its words.
    @MainActor
    private func row(_ app: XCUIApplication, _ row: Row) -> XCUIElement {
        let words: [String] = row.spoken + row.shown
        let byID = app.buttons["tabs.menu.\(row.id)"].firstMatch
        if byID.exists { return byID }
        // Not the grid's own (+), whose label is "New" too.
        return app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != 'tabs.overview.new'", argumentArray: [words])).firstMatch
    }

    @MainActor
    private func pinRow(_ app: XCUIApplication) -> XCUIElement { row(app, .pin) }

    /// The menu's four sections, top to bottom: New, Select Tabs, the workspace's rows, then Close
    /// All Tabs and Close Workspace, last.
    @MainActor
    func testMoreListsEveryWorkspaceActionInFourSections() throws {
        for appearance in ["dark", "light"] {
            let app = openGrid(appearance: appearance)
            openMore(app)
            shot(app, "more-\(appearance)")
            let rows: [(Row, String)] = [(.newTab, "New"), (.selectTabs, "Select Tabs"), (.rename, "Rename…"), (.appearance, "Appearance"),
                                         (.pin, "Pin or Unpin"), (.unread, "Mark as Read or Unread"), (.duplicate, "Duplicate"),
                                         (.group, "Move to Group…"), (.closeAll, "Close All Tabs"), (.close, "Close Workspace")]
            for (r, name) in rows {
                XCTAssertTrue(row(app, r).exists, "\(appearance): \(name) in More's menu\n\(app.debugDescription)")
            }
            let order = rows.map { row(app, $0.0).frame.minY }
            XCTAssertEqual(order, order.sorted(), "\(appearance): the menu's order \(order)")
            app.terminate()
        }
    }

    /// A workspace of forty tabs: the same menu, whole and on screen, over the scrolled grid.
    @MainActor
    func testManyTabs() throws {
        for appearance in ["dark", "light"] {
            let app = openGrid(appearance: appearance, workspace: "ws-strip",
                               environment: ["CMUX_MOBILE_MOCK_STRIP": "1", "CMUX_MOBILE_MOCK_STRIP_TABS": "40"])
            openMore(app)
            shot(app, "more-many-tabs-\(appearance)")
            let screen = app.windows.firstMatch.frame
            for r in [Row.newTab, .selectTabs, .rename, .duplicate, .closeAll, .close] {
                let found = row(app, r)
                XCTAssertTrue(found.exists && screen.contains(found.frame), "\(appearance): \(r.id) on screen with forty tabs\n\(app.debugDescription)")
            }
            app.terminate()
        }
    }

    /// New opens on the grid's (+) options; choosing one opens a new tab, as (+) does: the grid
    /// zooms into it, and the grid counts one tab more.
    @MainActor
    func testNewOpensATabAsThePlusButtonDoes() throws {
        let app = openGrid()
        let before = (1 ... 60).first { app.gridTabCount($0).exists }
        openMore(app)
        let new = row(app, .newTab)
        new.tap()
        let terminal = app.buttons["New Terminal"].firstMatch
        if terminal.waitForExistence(timeout: 3) {
            pause(1.0)
            shot(app, "new-submenu")
            terminal.tap()
        }
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForNonExistence(timeout: 10), "the grid zooms into the new tab\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "new-tab-page")
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10))
        tabs.tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 10))
        if let before {
            XCTAssertTrue(app.gridTabCount(before + 1).waitForExistence(timeout: 10), "\(before + 1) tabs after New\n\(app.debugDescription)")
        }
    }

    /// Select Tabs enters the grid's selection, as a card's Select Tabs does, with no tab chosen.
    @MainActor
    func testSelectTabsEntersSelection() throws {
        let app = openGrid()
        openMore(app)
        row(app, .selectTabs).tap()
        XCTAssertTrue(app.buttons["tabs.select.done"].waitForExistence(timeout: 5), "Select Tabs' Done\n\(app.debugDescription)")
        let title = app.staticTexts["tabs.select.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5) && title.label == "Select Tabs", "no tab chosen yet\n\(app.debugDescription)")
        pause(0.8)
        shot(app, "select-tabs")
        app.buttons["tabs.select.done"].tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 5), "the grid's More after Done")
    }

    /// Close All Tabs asks first, as before; Cancel keeps every tab.
    @MainActor
    func testCloseAllTabsAsksFirst() throws {
        let app = openGrid()
        openMore(app)
        row(app, .closeAll).tap()
        let confirm = app.buttons["tabs.closeAll.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Close All Tabs' question\n\(app.debugDescription)")
        pause(0.8)
        shot(app, "close-all-question")
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tabs.overview.more"].exists, "the grid after Cancel\n\(app.debugDescription)")
    }

    /// Appearance: Reset Color clears the workspace's color (its folder then has none to reset); a
    /// palette color sets it again; Set Icon… opens the Workspaces row's picker over the grid.
    @MainActor
    func testAppearanceColorsAndIcons() throws {
        let app = openGrid()
        openMore(app)
        row(app, .appearance).tap()
        let reset = app.buttons["Reset Color"].firstMatch
        XCTAssertTrue(reset.waitForExistence(timeout: 5), "the mock workspace's color can be reset\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "appearance-submenu")
        reset.tap()
        pause(0.8)
        openMore(app)
        row(app, .appearance).tap()
        let purple = app.buttons["Purple"].firstMatch
        XCTAssertTrue(purple.waitForExistence(timeout: 5), "the palette\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Reset Color"].firstMatch.exists, "no color to reset after Reset Color\n\(app.debugDescription)")
        purple.tap()
        pause(0.8)
        openMore(app)
        row(app, .appearance).tap()
        XCTAssertTrue(app.buttons["Reset Color"].firstMatch.waitForExistence(timeout: 5), "a color to reset after Purple\n\(app.debugDescription)")
        app.buttons["Set Icon…"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Set Icon"].waitForExistence(timeout: 5), "the icon picker\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "icon-picker")
    }

    /// Mark as Read / Unread flips, and the row says the other the next time the menu opens.
    @MainActor
    func testTheReadMarkFlips() throws {
        let app = openGrid()
        openMore(app)
        let before = row(app, .unread).label
        row(app, .unread).tap()
        pause(0.8)
        openMore(app)
        XCTAssertNotEqual(row(app, .unread).label, before, "the read mark's row after one tap")
    }

    /// Copy Link puts the workspace's link on the pasteboard, as its row's Copy Workspace Link:
    /// pasted into Rename…'s field (in the app, so no paste prompt), the field holds the link.
    @MainActor
    func testCopyLink() throws {
        let app = openGrid()
        openMore(app)
        let copy = row(app, .copyLink)
        guard copy.exists else {
            // The mock Mac sent no public id for this workspace: no link to copy, no row.
            return
        }
        copy.tap()
        pause(0.8)
        openMore(app)
        row(app, .rename).tap()
        let alert = app.alerts["Rename Workspace"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Rename Workspace's question\n\(app.debugDescription)")
        let field = alert.textFields.firstMatch
        field.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the field's Paste\n\(app.debugDescription)")
        paste.tap()
        pause(0.5)
        shot(app, "copy-link-pasted")
        XCTAssertTrue((field.value as? String ?? "").contains("cmux://workspace/"), "the pasted link, read \(String(describing: field.value))")
        alert.buttons["Cancel"].tap()
    }

    /// Pin pins, and the row is Unpin the next time the menu opens.
    @MainActor
    func testPinFlipsTheRow() throws {
        let app = openGrid()
        openMore(app)
        let before = pinRow(app).label
        shot(app, "pin-before")
        pinRow(app).tap()
        pause(0.8)
        openMore(app)
        shot(app, "pin-after")
        XCTAssertNotEqual(pinRow(app).label, before, "the pin row after one tap")
        XCTAssertTrue((Row.pin.spoken + Row.pin.shown).contains(pinRow(app).label), "the pin row reads \(pinRow(app).label)")
    }

    /// Move to Group… opens on the Mac's groups (when it has any) and Move Workspace to New Group;
    /// a workspace in a group also has Remove from Group, and its submenu leaves its own group out.
    @MainActor
    func testTheGroupSubmenu() throws {
        // The mock Mac Studio's groups: Ship and Docs hold rows (`ws-web` is in Ship), Later and Archive hold none.
        let grouped = ["CMUX_MOBILE_MOCK_GROUPS": "1", "CMUX_MOBILE_MOCK_EMPTY_GROUPS": "1"]
        let cases: [(name: String, workspace: String, environment: [String: String], groups: [String], inGroup: Bool)] = [
            ("no-groups", "ws-cmux", [:], [], false),
            ("groups", "ws-cmux", grouped, ["Ship", "Docs"], false),
            ("in-a-group", "ws-web", grouped, ["Docs"], true),
        ]
        for c in cases {
            let app = openGrid(workspace: c.workspace, environment: c.environment)
            openMore(app)
            shot(app, "more-\(c.name)")
            XCTAssertEqual(row(app, .ungroup).exists, c.inGroup, "\(c.name): Remove from Group\n\(app.debugDescription)")
            row(app, .group).tap()
            XCTAssertTrue(app.buttons["Move Workspace to New Group"].firstMatch.waitForExistence(timeout: 5),
                          "\(c.name): the submenu's New Group row\n\(app.debugDescription)")
            pause(1.2)
            shot(app, "group-submenu-\(c.name)")
            for group in c.groups {
                XCTAssertTrue(app.buttons[group].firstMatch.exists, "\(c.name): the group \(group) in the submenu\n\(app.debugDescription)")
            }
            if c.inGroup {
                XCTAssertFalse(app.buttons["Ship"].firstMatch.exists, "\(c.name): its own group is not a choice\n\(app.debugDescription)")
            }
            app.terminate()
        }
    }

    /// The workspace's rows stand under its name: the header is between Select Tabs and Rename….
    @MainActor
    func testTheWorkspacesNameHeadsItsRows() throws {
        let app = openGrid()
        openMore(app)
        let top = row(app, .selectTabs).frame.maxY
        let bottom = row(app, .rename).frame.minY
        let named = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] 'cmux'")).allElementsBoundByIndex
        let header = named.first { $0.frame.midY > top && $0.frame.midY < bottom }
        XCTAssertNotNil(header, "the workspace's name between Select Tabs (\(top)) and Rename… (\(bottom))\n\(app.debugDescription)")
    }

    /// The short rows are read in full by VoiceOver ("Rename Workspace", not "Rename…"). The row
    /// that opens the submenu is the one the system's menu reads by its title, whatever label it
    /// is given (iOS 27.2): "Move to Group…".
    @MainActor
    func testVoiceOverReadsTheRowsInFull() throws {
        let app = openGrid(workspace: "ws-web", environment: ["CMUX_MOBILE_MOCK_GROUPS": "1", "CMUX_MOBILE_MOCK_EMPTY_GROUPS": "1"])
        openMore(app)
        for expected in [Row.rename, .pin, .ungroup, .duplicate] {
            let found = row(app, expected)
            XCTAssertTrue(found.exists, "the row \(expected.id)\n\(app.debugDescription)")
            XCTAssertTrue(expected.spoken.contains(found.label), "\(expected.id) reads \u{201C}\(found.label)\u{201D}, not one of \(expected.spoken)")
        }
        let group = row(app, .group)
        XCTAssertTrue(group.exists, "the row \(Row.group.id)\n\(app.debugDescription)")
        XCTAssertTrue((Row.group.spoken + Row.group.shown).contains(group.label), "\(Row.group.id) reads \u{201C}\(group.label)\u{201D}")
    }

    /// Rename… asks over the grid (the grid's Done is still there under the alert), and the new
    /// name is the grid's title.
    @MainActor
    func testRenameAsksOverTheGrid() throws {
        let app = openGrid()
        openMore(app)
        row(app, .rename).tap()
        let alert = app.alerts["Rename Workspace"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Rename Workspace's question\n\(app.debugDescription)")
        pause(0.6)
        shot(app, "rename-alert")
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.exists, "the name's field")
        field.typeText("-renamed")
        alert.buttons["Rename"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        pause(0.8)
        shot(app, "renamed-grid")
        XCTAssertTrue(app.buttons["tabs.overview.more"].exists, "the grid is still shown after the rename\n\(app.debugDescription)")
        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '-renamed'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the grid's title after the rename\n\(app.debugDescription)")
    }

    /// Close Workspace asks first; Cancel keeps the grid; confirmed, the screen is Workspaces and
    /// the workspace's row is gone.
    @MainActor
    func testCloseWorkspaceAsksThenLeavesForWorkspaces() throws {
        let app = openGrid()
        openMore(app)
        app.buttons["Close Workspace"].firstMatch.tap()
        // The question (a popover on iPhone, pointing at More, with no Cancel row: a tap outside cancels).
        let question = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Close \u{201C}'")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 5), "Close Workspace's question\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Its tabs close on'")).firstMatch.exists,
                      "the question says where the tabs close\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "close-question")
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap() }
        XCTAssertTrue(question.waitForNonExistence(timeout: 5), "the question after a tap outside it\n\(app.debugDescription)")
        pause(0.8)
        XCTAssertTrue(app.buttons["tabs.overview.more"].exists, "the grid after Cancel\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["workspace.row.ws-cmux"].exists, "still in the workspace after Cancel")

        openMore(app)
        app.buttons["Close Workspace"].firstMatch.tap()
        XCTAssertTrue(question.waitForExistence(timeout: 5), "the question again\n\(app.debugDescription)")
        pause(1.0)
        // The question's own destructive button (the menu, with its row of the same name, is gone).
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Close Workspace'")).firstMatch
        XCTAssertTrue(confirm.exists, "the question's Close Workspace\n\(app.debugDescription)")
        confirm.tap()
        let other = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.' AND identifier != 'workspace.row.ws-cmux'")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 10), "back on Workspaces\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "after-close-workspaces")
        XCTAssertFalse(app.buttons["workspace.row.ws-cmux"].exists, "the closed workspace's row is gone\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["tabs.overview.more"].exists, "the grid is gone")
    }
}
