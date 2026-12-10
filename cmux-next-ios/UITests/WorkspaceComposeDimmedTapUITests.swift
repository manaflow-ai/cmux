import XCTest

/// New Workspace (the Workspaces toolbar button) takes its own tap in every state (Aziz, 2026-12-09:
/// "Our bottom right + button in iOS app doesnt accept clicks [...] when everything is dimmed (e.g.
/// app is Updating)").
///
/// On `-cmux-mobile-demo updating-workspaces-unlinked` (DemoDriver+UpdatingToast.swift) the list's
/// rows turn to their last-known, dimmed rows while every Mac's link connects again, so no Mac can
/// take a new workspace and New Workspace is dimmed; "Updating…" shows in the top toast after its
/// 10 s bound. A tap on New Workspace must say why in the app's toast ("Not connected to Mac Studio.
/// Reconnecting…") and open nothing (the base's disabled button took the tap and said nothing). Then,
/// with the list answered and the link up, a tap on it makes a workspace and opens it, with no reason.
/// Light and dark; each step attaches a frame (`compose-dimmed-<step>-<look>`).
final class WorkspaceComposeDimmedTapUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testDimmedNewWorkspaceTakesItsTapLight() { run("light") }
    @MainActor func testDimmedNewWorkspaceTakesItsTapDark() { run("dark") }

    /// The list answers this long after the page shows: past the Updating toast's 10 s bound and
    /// the dimmed steps, short enough to see New Workspace work again in the same run.
    static let updateSeconds: TimeInterval = 40

    @MainActor
    private func run(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let shown = Date()
        let button = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 30), "\(look): New Workspace\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "\(look): the rows\n\(app.debugDescription)")
        attach(app, "compose-dimmed-0-normal-\(look)")

        // "Updating…": the list dimmed, New Workspace dimmed.
        let updating = app.descendants(matching: .any)["workspaces.updating"].firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 20), "\(look): the Updating toast\n\(app.debugDescription)")
        pause(0.8)
        attach(app, "compose-dimmed-1-updating-\(look)")

        // The tap where a person taps: the button's middle.
        let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x, dy: center.y)).tap()

        // The toast lives about 4 s: its frame and words are taken the moment it shows.
        let reason = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Reconnecting…")).firstMatch
        let saidWhy = reason.waitForExistence(timeout: 5)
        attach(app, "compose-dimmed-2-after-tap-\(look)")
        attachNote("compose-dimmed-toast-\(look)", (try? reason.snapshot().label) ?? "-")
        XCTAssertTrue(saidWhy, "\(look): a tap on the dimmed New Workspace says why\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].exists, "\(look): the list is still on screen")

        // Answered and linked: New Workspace is enabled again.
        let left = Self.updateSeconds + 3 - Date().timeIntervalSince(shown)
        if left > 0 { pause(left) }
        let gone = NSPredicate(format: "exists == false")
        _ = XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: updating)], timeout: 15)
        pause(1)
        attach(app, "compose-dimmed-3-linked-\(look)")
        // Linked, its tap makes a workspace and opens it: the list leaves the screen, and no reason shows.
        let listRow = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "\(look): New Workspace, linked")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: button.frame.midX, dy: button.frame.midY)).tap()
        let opened = XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: listRow)], timeout: 10) == .completed
        pause(0.6)
        attach(app, "compose-dimmed-4-linked-opened-\(look)")
        XCTAssertTrue(opened, "\(look): linked, a tap on New Workspace makes a workspace and opens it\n\(app.debugDescription)")
        XCTAssertFalse(reason.exists, "\(look): linked, a tap on New Workspace said a reason")
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"] = "\(Self.updateSeconds)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-demo", "updating-workspaces-unlinked"]
        app.launch()
        // The space chooser, when the mock account asks (its first row, Personal).
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 4) { choose.buttons.element(boundBy: 0).tap() }
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachNote(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
