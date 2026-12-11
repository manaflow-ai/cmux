import XCTest

/// Aziz, 2026-12-03, on his iPhone (build 72af8318): "a weird glass circle background somewhere
/// behind the spinner" on the Workspaces list's pull to refresh. The wheel turned on a 40 pt glass
/// circle for the first 0.25 s of each refresh. Now the wheel is all it draws, as the system's.
///
/// The Workspaces list (mock data, the list rig's 3 s refresh): a short pull that is let go before
/// the refresh distance (a cancelled pull), then a full pull that refreshes and ends, in light and
/// in dark. Frames of each moment are attached; the run's video (`video`) is the frame-by-frame proof.
final class WorkspacesPullToRefreshUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testPullToRefreshLight() { pull(appearance: "light") }

    @MainActor func testPullToRefreshDark() { pull(appearance: "dark") }

    @MainActor
    private func launch(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The list rig's refresh: no live Mac, a refresh that lasts 3 s, and the pull's readout.
        app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "3"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func pull(appearance: String) {
        let app = launch(appearance: appearance)
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-cmux"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the Workspaces rows\n\(app.debugDescription)")
        sleep(1)
        attach(app, "ws-ptr-1-idle-\(appearance)")
        let top = row.frame.minY

        // A cancelled pull: the ticks fill in, the finger lets go short of the refresh distance,
        // the list springs back, and nothing refreshes.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: top + 10))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 110)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        sleep(1)
        attach(app, "ws-ptr-2-after-cancelled-pull-\(appearance)")
        let rest = row.frame.minY
        XCTAssertLessThan(rest - top, 80, "a short pull refreshed: at most the search drawer opens")

        // A full pull: top of the list to the bottom of the screen, held, then let go.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        attach(app, "ws-ptr-3-refreshing-\(appearance)")
        // The refresh runs 3 s, then the wheel shrinks away.
        sleep(5)
        attach(app, "ws-ptr-4-done-\(appearance)")
        XCTAssertTrue(abs(row.frame.minY - rest) < 2 || abs(row.frame.minY - top) < 2,
                      "the rows moved for the refresh (\(row.frame.minY); top \(top), rest \(rest))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
