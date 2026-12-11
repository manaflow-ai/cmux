import XCTest

/// Aziz, 2026-12-06: Mail's and Conductor's toolbars morph from one screen into the next on a push
/// ("the toolbar transitions beautifully as we move from one screen to another"). A pushed workspace
/// now keeps the system navigation bar, so UIKit morphs the Workspaces list's items (the sidebar
/// button, the filter and New Workspace) into the page's Back and Tabs and back again.
///
/// The test walks list -> workspace -> grid -> page -> list, checks the bar is the system's at every
/// step (one Back in the bar, the kit drawing none of its own), that the strip under the bar still
/// takes a tap, and attaches a frame at each step (mid-push and mid-pop too). Each check prints a
/// `CMUX_PUSH_MORPH` line.
final class WorkspacePushToolbarMorphUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux-mobile-term-no-intro"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The navigation bar's Back (the system's: the bar's first button on a pushed page).
    @MainActor
    private func systemBack(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons.element(boundBy: 0)
    }

    @MainActor
    func testWorkspacePushMorphsTheNavigationBarDark() { walk("dark") }

    @MainActor
    func testWorkspacePushMorphsTheNavigationBarLight() { walk("light") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        for workspace in ["ws-cmux", "ws-web"] {
            let step = "\(look)-\(workspace)"
            let row = app.buttons["workspace.row.\(workspace)"]
            XCTAssertTrue(row.waitForExistence(timeout: 20), "\(step): row\n\(app.debugDescription)")
            attach(app, "\(step)-1-list")
            row.tap()
            // Mid-push: the bar's items are on their way from the list's to the page's.
            attach(app, "\(step)-2-push")
            let page = app.descendants(matching: .any)["workspace.\(workspace)"]
            XCTAssertTrue(page.waitForExistence(timeout: 15), "\(step): workspace not shown")
            let tabs = app.navigationBars.buttons["workspace.tabs"]
            XCTAssertTrue(tabs.waitForExistence(timeout: 10), "\(step): no Tabs in the navigation bar\n\(app.debugDescription)")
            let back = systemBack(app)
            print("CMUX_PUSH_MORPH \(step) page: bar back=\(back.exists ? back.label : "none") tabs=\(tabs.exists)")
            XCTAssertTrue(back.exists && back.isHittable, "\(step): no system Back")
            // The kit draws no Back or Tabs of its own under the bar's.
            let kitBacks = app.buttons.matching(NSPredicate(format: "label == 'Back' AND NOT (identifier == 'BackButton')"))
                .allElementsBoundByIndex.filter { $0.isHittable && $0.frame.minY < 140 && $0.frame.minX < 80 }
            XCTAssertLessThanOrEqual(kitBacks.count, 1, "\(step): a second Back under the bar's")
            attach(app, "\(step)-3-page")

            // The strip under the bar still takes a touch: its active chip, in the middle of the bar's
            // row, tapped by its point on screen (a raw touch, which the navigation bar over it would
            // swallow), opens the tab's drawer. The readings go in the frame's name (the run keeps
            // attachments, not the test's prints).
            let marker = app.descendants(matching: .any)["workspace.navPassThrough"]
            let active = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
                .first { $0.isSelected }
            XCTAssertNotNil(active, "\(step): no active strip chip\n\(app.debugDescription)")
            if let active {
                let frame = active.frame
                let before = marker.exists ? (marker.value as? String ?? "?") : "no-marker"
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
                let drawer = app.descendants(matching: .any)["tabs.tabDrawer"]
                let reached = drawer.waitForExistence(timeout: 5)
                let after = marker.exists ? (marker.value as? String ?? "?") : "no-marker"
                let reading = "\(reached ? "REACHED" : "SWALLOWED") at \(Int(frame.midX)),\(Int(frame.midY)) before[\(before)] after[\(after)]"
                attach(app, "\(step)-4-strip-tap \(reading)")
                XCTAssertTrue(reached, "\(step): a tap on the strip under the bar did not reach it: \(reading)")
                // The drawer covers the bar's row as it covered the kit's own Back and Tabs: the bar
                // fades with the kit's row (to nothing, taking no touch) and comes back as it closes.
                if reached {
                    let barBackHittable = systemBack(app).exists && systemBack(app).isHittable
                    let barTabsHittable = tabs.exists && tabs.isHittable
                    attach(app, "\(step)-4b-drawer-bar back=\(barBackHittable) tabs=\(barTabsHittable)")
                    XCTAssertFalse(barBackHittable || barTabsHittable, "\(step): the bar's Back or Tabs over the open drawer")
                }
                if reached {
                    let close = app.descendants(matching: .any)["tabs.tabDrawer.close"]
                    if close.exists { close.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap() }
                    _ = drawer.waitForNonExistence(timeout: 5)
                    XCTAssertTrue(tabs.waitForExistence(timeout: 3) && tabs.isHittable, "\(step): Tabs did not come back after the drawer")
                }
            }

            // Tabs opens the grid; the bar keeps Back, with the workspace as its title.
            tabs.tap()
            let gridTitle = app.navigationBars.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", workspace == "ws-cmux" ? "cmux" : "")).firstMatch
            _ = gridTitle.waitForExistence(timeout: 8)
            attach(app, "\(step)-5-grid")
            print("CMUX_PUSH_MORPH \(step) grid: back=\(systemBack(app).exists) title=\(gridTitle.exists ? gridTitle.label : "none")")
            XCTAssertTrue(systemBack(app).exists, "\(step): the grid lost Back")
            // The grid's More is the bar's own item (so a pop morphs it), alone in the top row.
            let barMore = app.navigationBars.buttons["tabs.overview.more"]
            XCTAssertTrue(barMore.waitForExistence(timeout: 5), "\(step): the grid's More is not in the bar\n\(app.debugDescription)")
            XCTAssertEqual(app.buttons.matching(identifier: "tabs.overview.more").count, 1, "\(step): a second More beside the bar's")

            // Back from the grid leaves the workspace (as the old grid header's Back did).
            // The bar's Back; on a build whose page draws its own (the base, for a before recording),
            // that one, so the same walk records both.
            if systemBack(app).exists { systemBack(app).tap() } else { app.buttons["Workspaces"].firstMatch.tap() }
            attach(app, "\(step)-6-pop")
            let home = app.buttons["workspace.row.\(workspace)"].waitForExistence(timeout: 10)
            print("CMUX_PUSH_MORPH \(step) back: \(home ? "workspaces" : "STILL IN WORKSPACE")")
            XCTAssertTrue(home, "\(step): Back did not reach Workspaces")
            // The list's own bar is back (its New Workspace item), not left hidden or half-morphed.
            XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 5), "\(step): the list has no bar")
            attach(app, "\(step)-7-list-again")
        }
    }
}
