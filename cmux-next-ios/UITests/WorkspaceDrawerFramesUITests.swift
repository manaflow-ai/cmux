import XCTest

/// Aziz, 2026-12-08: the tab drawer must open "exactly as it does before, frame by frame" now that a
/// pushed workspace's Back and Tabs are the navigation bar's. This walk does the same on any build
/// (the base draws its own Back and Tabs, a host-bar build the system's): open a workspace, tap the
/// active strip chip, let the drawer open and settle, close it. The run's video is cut and compared
/// frame by frame against the same walk on the base.
final class WorkspaceDrawerFramesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testTabDrawerOpensAndClosesDark() {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .dark
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux-mobile-term-no-intro"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()

        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 20), "row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-cmux"].waitForExistence(timeout: 15), "workspace not shown")
        // Settle: the push and the strip's first layout are over before the drawer opens.
        Thread.sleep(forTimeInterval: 1.5)

        for round in 1...2 {
            let active = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
                .first { $0.isSelected }
            XCTAssertNotNil(active, "no active strip chip\n\(app.debugDescription)")
            guard let active else { return }
            let frame = active.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            let drawer = app.descendants(matching: .any)["tabs.tabDrawer"]
            XCTAssertTrue(drawer.waitForExistence(timeout: 5), "round \(round): the drawer did not open")
            Thread.sleep(forTimeInterval: 1.2)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "drawer-open-\(round)"
            shot.lifetime = .keepAlways
            add(shot)
            let close = app.descendants(matching: .any)["tabs.tabDrawer.close"]
            if close.exists { close.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap() }
            XCTAssertTrue(drawer.waitForNonExistence(timeout: 5), "round \(round): the drawer did not close")
            Thread.sleep(forTimeInterval: 1.5)
        }
    }
}
