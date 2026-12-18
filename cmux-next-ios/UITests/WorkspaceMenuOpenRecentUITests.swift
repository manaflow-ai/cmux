import XCTest

/// The New Workspace menu's Open Recent ▸ opens its folders in place and closes them again, with a Mac
/// whose agents keep working (`CMUX_MOBILE_MOCK_AGENTS_TICK=1`) and with an idle one. Run with `video`:
/// Aziz, 2026-12-17, "when i open / collapse open recent the menu looks like it's being cut in half
/// momentarily with one half sliding up". `OpenRecentMenuStableTests` counts the menu's builds.
final class WorkspaceMenuOpenRecentUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    private func openAndClose(agentsAtWork: Bool) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if agentsAtWork { app.launchEnvironment["CMUX_MOBILE_MOCK_AGENTS_TICK"] = "1" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces"]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        Self.pause(4)
        pickTeamIfAsked(app)
        let id = agentsAtWork ? "agents-at-work" : "idle"
        for round in 1 ... 2 {
            XCTAssertNil(C.longPress(C.any(app, "workspaces.new"), "New Workspace button"))
            let row = app.buttons["Open Recent"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(id) round \(round): no Open Recent in the menu")
            Self.pause(1.0)
            row.tap()
            Self.pause(1.6)
            XCTAssertTrue(app.buttons["web"].firstMatch.exists, "\(id) round \(round): Open Recent did not show its folders")
            attachShot(group: "Open Recent", id: "\(id)-open-\(round)", look: .light, miss: nil)
            // The open submenu's own title row closes it.
            app.buttons["Open Recent"].firstMatch.tap()
            Self.pause(1.6)
            // Out of the menu: a tap at the bottom of the list.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.8)).tap()
            Self.pause(1.0)
        }
        app.terminate()
    }

    @MainActor
    func testOpenRecentWhileAgentsWork() { openAndClose(agentsAtWork: true) }

    @MainActor
    func testOpenRecentIdle() { openAndClose(agentsAtWork: false) }
}
