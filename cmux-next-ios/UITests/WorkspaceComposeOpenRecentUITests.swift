import XCTest

/// The compose panel's Open Recent row opens its folders in place, and closes them again, as one
/// panel that grows and shrinks (Aziz, 2026-12-17: "when i open / collapse open recent the menu looks
/// like it's being cut in half momentarily with one half sliding up"). Run with `video`: the frames
/// of each opening and closing show one list of options, never two overlapping copies. The kit test
/// `WorkspaceComposeOpenRecentTests` counts the copies.
final class WorkspaceComposeOpenRecentUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    func testOpenRecentOpensAndClosesInOnePanel() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces"]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        Self.pause(4)
        pickTeamIfAsked(app)
        XCTAssertNil(C.tap(C.any(app, "workspaces.new"), "New Workspace compose button"))
        Self.pause(1.2)
        let row = C.any(app, "workspaces.openRecent")
        for round in 1 ... 2 {
            XCTAssertNil(C.tap(row, "Open Recent (open \(round))"))
            Self.pause(1.6)
            XCTAssertTrue(C.any(app, "workspaces.recent.web").exists, "round \(round): Open Recent did not show its folders")
            attachShot(group: "Open Recent", id: "open-\(round)", look: .light, miss: nil)
            XCTAssertNil(C.tap(row, "Open Recent (close \(round))"))
            Self.pause(1.6)
            XCTAssertFalse(C.any(app, "workspaces.recent.web").exists, "round \(round): Open Recent did not close")
        }
    }
}
