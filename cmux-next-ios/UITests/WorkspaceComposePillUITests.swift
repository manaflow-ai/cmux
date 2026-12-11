import XCTest

/// The open compose panel's New Workspace is the pill at its bottom, for VoiceOver and taps alike:
/// its accessibility frame is the pill's, not the whole glass panel's. On iOS 27 the panel's glass
/// gave the pill the panel's frame, so its activation point (the frame's middle) fell on another
/// option, Browse Folders, and a tap there opened the folder browser instead of starting.
final class WorkspaceComposePillUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheOpenPanelsNewWorkspaceIsThePillOnly() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // A Mac's folders allowed afresh, so Browse Folders… is offered whatever an earlier test chose.
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-reset-folder-access"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button\n\(app.debugDescription)")
        new.tap()
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        let browse = app.buttons.matching(identifier: "workspaces.browseFolders").firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the compose panel opened\n\(app.debugDescription)")
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "the panel's options\n\(app.debugDescription)")
        // The open animation ends within half a second: wait until the pill's frame holds still.
        var last = primary.frame
        var still = 0
        let deadline = Date().addingTimeInterval(5)
        while still < 3 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            let now = primary.frame
            still = now == last ? still + 1 : 0
            last = now
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "compose-panel-open"
        shot.lifetime = .keepAlways
        add(shot)
        let pill = primary.frame
        // The pill is 46 pt tall; the whole panel is hundreds.
        XCTAssertLessThan(pill.height, 80, "New Workspace's frame is the pill, not the panel: \(pill)\n\(app.debugDescription)")
        XCTAssertFalse(pill.intersects(browse.frame), "New Workspace doesn't cover Browse Folders: \(pill) vs \(browse.frame)")
        XCTAssertGreaterThanOrEqual(pill.minY, browse.frame.maxY, "the pill sits below the options: \(pill)")
        app.terminate()
    }
}
