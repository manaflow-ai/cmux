import XCTest

/// A new workspace that fails says why in plain words, with Retry when a second try can work
/// (Aziz, 2026-12-04, TestFlight over 5G: "why does creating an agent in a new workspace give me
/// this error", the toast "Couldn't create a workspace on Aziz's MacBook Pro (NIGHTLY)" with no
/// reason and nothing to do). Mock data: `-cmux-mobile-lose-next-create` loses the next create's
/// link as a live keyed create ends after its waits; `-cmux-mobile-busy-next-create` finds the Mac
/// busy; `-cmux-mobile-unreachable-next-create` has no link in the create's wait;
/// `-cmux-mobile-refuse-next-create` is the Mac's own refusal (no Retry).
final class NewWorkspaceFailureReasonUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testALostLinkSaysWhyAndRetryOpensTheWorkspace() {
        for look in Self.looks {
            let app = launch(["-cmux-mobile-lose-next-create"], look: look)
            tapNewWorkspace(app)
            expectToast(app, detail: "dropped before it answered", "\(look): the lost link is said")
            let retry = app.descendants(matching: .any)["toast.action"].firstMatch
            XCTAssertTrue(retry.waitForExistence(timeout: 5), "\(look): Retry is offered\n\(app.debugDescription)")
            XCTAssertEqual(retry.label, "Retry")
            attach(app, "1-lost-link-toast-\(look)")
            retry.tap()
            // The same placeholder comes back and opens; the mock Mac makes it this time.
            let page = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.new-'")).firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 20), "\(look): Retry opens the new workspace\n\(app.debugDescription)")
            XCTAssertFalse(app.descendants(matching: .any)["toast.action"].exists, "\(look): the failed toast is gone")
            attach(app, "2-retry-opened-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testABusyMacSaysSo() {
        for look in Self.looks {
            let app = launch(["-cmux-mobile-busy-next-create"], look: look)
            tapNewWorkspace(app)
            expectToast(app, detail: "was busy and didn't make it", "\(look): the busy Mac is said")
            attach(app, "3-busy-toast-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testNoLinkToTheMacSaysSoWithRetry() {
        for look in Self.looks {
            let app = launch(["-cmux-mobile-unreachable-next-create"], look: look)
            tapNewWorkspace(app)
            expectToast(app, detail: "isn't connected to", "\(look): no link is said")
            XCTAssertTrue(app.descendants(matching: .any)["toast.action"].waitForExistence(timeout: 5),
                          "\(look): Retry is offered\n\(app.debugDescription)")
            attach(app, "5-not-connected-toast-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testTheMacsOwnRefusalIsItsWordsWithoutRetry() {
        for look in Self.looks {
            let app = launch(["-cmux-mobile-refuse-next-create"], look: look)
            tapNewWorkspace(app)
            expectToast(app, detail: "is a new folder on this Mac", "\(look): the Mac's reason is said")
            XCTAssertFalse(app.descendants(matching: .any)["toast.action"].exists, "\(look): no Retry for the Mac's refusal")
            attach(app, "4-refused-toast-\(look)")
            app.terminate()
        }
    }

    private static let looks = ["light", "dark"]

    @MainActor
    private func expectToast(_ app: XCUIApplication, detail: String, _ message: String) {
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't create a workspace on")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "\(message): the toast\n\(app.debugDescription)")
        let reason = app.descendants(matching: .any)["toast.detail"].firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 5), "\(message): its reason line\n\(app.debugDescription)")
        if !reason.label.contains(detail) {
            attach(app, "FAIL-\(message)")
            XCTFail("\(message): reason was \(reason.label)")
        }
    }

    @MainActor
    private func launch(_ extra: [String], look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func tapNewWorkspace(_ app: XCUIApplication) {
        // The compose button opens its panel; the panel's New Workspace pill is the plain start.
        let new = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button\n\(app.debugDescription)")
        new.tap()
        let primary = app.descendants(matching: .any)["workspaces.new.primary"].firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the compose panel's New Workspace\n\(app.debugDescription)")
        primary.tap()
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
