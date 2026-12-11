import XCTest

/// T75 (Aziz, 2026-12-10): "chief shows up as a tab when it's not a part of the workspace list." A
/// Mac with a second window gives that window its own Home: a workspace titled "Chief" holding
/// Home's page first (the Mac's `WorkspaceModel.isWindowHome`). The Mac's sidebar never lists it
/// as a workspace row; the phone listed it, pinned between other pinned workspaces. The
/// `workspaces-window-home` demo feeds the Mac's rows through the app's own `DaemonTree`, with a
/// pinned and an unpinned window Home: neither is a Workspaces row nor a search result, the
/// other rows keep their order, and the Chief tab still opens Chief.
final class WindowHomeNotAWorkspaceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testWindowHomeIsNotAWorkspaceRowLight() { check(dark: false) }
    @MainActor func testWindowHomeIsNotAWorkspaceRowDark() { check(dark: true) }

    @MainActor private func check(dark: Bool) {
        let mode = dark ? "dark" : "light"
        var app = launch(dark: dark)
        defer { app.terminate() }
        let first = app.descendants(matching: .any)["workspace.row.wh-1"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 30), "\(mode): the Mac's rows show\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 0.8)
        attach(app, "window-home-\(mode)-1-list")
        let pinnedHome = app.descendants(matching: .any)["workspace.row.wh-3"].firstMatch
        let unpinnedHome = app.descendants(matching: .any)["workspace.row.wh-7"].firstMatch
        XCTAssertFalse(pinnedHome.exists, "\(mode): the pinned window Home is not a Workspaces row")
        XCTAssertFalse(unpinnedHome.exists, "\(mode): the unpinned window Home is not a Workspaces row")
        // The other rows keep the Mac's order: the pinned ones, then the rest.
        let order = ["wh-1", "wh-2", "wh-4", "wh-5", "wh-6", "wh-8"].map { app.descendants(matching: .any)["workspace.row.\($0)"].firstMatch }
        let ys = order.filter(\.exists).map(\.frame.minY)
        XCTAssertEqual(ys, ys.sorted(), "\(mode): the other rows keep their order (\(ys))")
        XCTAssertTrue(order[2].exists, "\(mode): the pinned row after Chief's place is listed")
        app.swipeUp()
        Thread.sleep(forTimeInterval: 0.6)
        attach(app, "window-home-\(mode)-2-unpinned")
        XCTAssertFalse(unpinnedHome.exists, "\(mode): the unpinned window Home is not listed below either")
        XCTAssertTrue(app.descendants(matching: .any)["workspace.row.wh-8"].firstMatch.exists, "\(mode): the row after it is")
        app.swipeDown()
        app.swipeDown()

        // Search: "Chief" finds no workspace on this Mac.
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(mode): the search field\n\(app.debugDescription)")
        field.tap()
        field.typeText("Chief")
        Thread.sleep(forTimeInterval: 1.0)
        attach(app, "window-home-\(mode)-3-search")
        XCTAssertFalse(pinnedHome.exists, "\(mode): search does not find the pinned window Home")
        XCTAssertFalse(unpinnedHome.exists, "\(mode): search does not find the unpinned window Home")
        field.typeText(XCUIKeyboardKey.delete.rawValue + String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "stress")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(app.descendants(matching: .any)["workspace.row.wh-1"].firstMatch.exists, "\(mode): search still finds the others")
        attach(app, "window-home-\(mode)-4-search-others")
        app.terminate()

        // The Chief tab still opens Chief (a fresh launch: search's keyboard covers the tab bar).
        app = launch(dark: dark)
        XCTAssertTrue(app.descendants(matching: .any)["workspace.row.wh-1"].firstMatch.waitForExistence(timeout: 30),
                      "\(mode): the Mac's rows show again")
        let chief = app.tabBars.buttons["Chief"]
        XCTAssertTrue(chief.waitForExistence(timeout: 10), "\(mode): the tab bar has Chief")
        chief.tap()
        XCTAssertTrue(chief.isSelected, "\(mode): Chief opens")
        Thread.sleep(forTimeInterval: 1.5)
        attach(app, "window-home-\(mode)-5-chief-tab")
        app.tabBars.buttons["Workspaces"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.row.wh-1"].firstMatch.waitForExistence(timeout: 10), "\(mode): back on Workspaces")
        XCTAssertFalse(app.descendants(matching: .any)["workspace.row.wh-3"].firstMatch.exists, "\(mode): still no Chief row after the round trip")
        attach(app, "window-home-\(mode)-6-back-on-workspaces")
    }

    @MainActor private func launch(dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", "workspaces-window-home"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
