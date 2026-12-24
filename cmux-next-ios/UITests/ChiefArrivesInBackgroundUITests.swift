import XCTest

/// Lawrence, 2026-12: "i have to focus app before updates (to chief) come in, is it possible to get
/// it updated in bg so the moment i open the app all the new messages already appear?" The link to
/// the Mac came back only once the app was active, and the messages after it.
///
/// The `chief-away` scene is a Chief that talks while the app is away, on a Mac whose link takes 6 s
/// to return: a message on screen sooner than that was here before the app was opened.
final class ChiefArrivesInBackgroundUITests: XCTestCase {
    /// Sooner than the scene's link (6 s), with room for a loaded simulator.
    private let beforeTheLink: TimeInterval = 3

    override func setUp() {
        continueAfterFailure = false
    }

    /// Backgrounded: the push woke the app and it read the message.
    @MainActor
    func testAMessageSentWhileAwayIsThereOnReturn() throws {
        let app = launch(mode: "wake")
        away(app)
        XCTAssertTrue(message(9, in: app).waitForExistence(timeout: beforeTheLink), "the new message, before the link\n\(app.debugDescription)")
        attach(app, "wake-2-return")
        pastTheLink()
        XCTAssertTrue(message(9, in: app).exists, "the Mac's page keeps it")
        attach(app, "wake-3-link-back")
    }

    /// Many messages while away: the newest is on screen, and so is the one before it.
    @MainActor
    func testManyMessagesSentWhileAwayAreThereOnReturn() throws {
        let app = launch(mode: "wake", count: 40)
        away(app)
        XCTAssertTrue(message(48, in: app).waitForExistence(timeout: beforeTheLink), "the newest of 40\n\(app.debugDescription)")
        XCTAssertTrue(message(47, in: app).exists, "and the one before it")
        attach(app, "many-2-return")
    }

    /// No network during the wake: what the notifications showed is there, once, and the Mac's own
    /// copy takes its place when the link is back.
    @MainActor
    func testWithNoNetworkTheNotifiedMessageIsThereOnReturn() throws {
        let app = launch(mode: "offline")
        away(app)
        try notifiedThenReplaced(app, "offline")
    }

    /// iOS ended the app while it was away (or the person swiped it away): the same at the next launch.
    @MainActor
    func testAfterTheAppWasEndedTheNotifiedMessageIsThereAtLaunch() throws {
        let first = launch(mode: "offline")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(first.wait(for: .runningBackground, timeout: 10), "the app in the background")
        first.terminate()
        let app = launch(mode: "offline", relaunch: true)
        try notifiedThenReplaced(app, "ended")
    }

    @MainActor
    private func notifiedThenReplaced(_ app: XCUIApplication, _ name: String) throws {
        let notified = app.cells["conversation.message.push:away-0"]
        XCTAssertTrue(notified.waitForExistence(timeout: beforeTheLink), "the notified message, before the link\n\(app.debugDescription)")
        attach(app, "\(name)-2-return")
        XCTAssertTrue(message(9, in: app).waitForExistence(timeout: 15), "the Mac's copy\n\(app.debugDescription)")
        XCTAssertFalse(notified.exists, "one copy of it")
        attach(app, "\(name)-3-link-back")
    }

    // MARK: Steps

    @MainActor
    private func message(_ seq: Int, in app: XCUIApplication) -> XCUIElement {
        app.cells["conversation.message.msg_local_\(seq)"]
    }

    @MainActor
    private func launch(mode: String, count: Int = 1, relaunch: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHIEF_AWAY"] = mode
        app.launchEnvironment["CMUX_MOBILE_CHIEF_AWAY_COUNT"] = String(count)
        if relaunch { app.launchEnvironment["CMUX_MOBILE_CHIEF_AWAY_RELAUNCH"] = "1" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-away"]
        app.launch()
        XCTAssertTrue(message(8, in: app).waitForExistence(timeout: 30), "Chief's transcript\n\(app.debugDescription)")
        if !relaunch {
            XCTAssertFalse(message(9, in: app).exists, "nothing new yet")
            attach(app, "\(mode)-\(count)-1-before")
        }
        return app
    }

    /// Home, some seconds, and back.
    @MainActor
    private func away(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "the app in the background")
        pause(3)
        app.activate()
    }

    private func pastTheLink() { pause(7) }

    /// The scene's own pace; nothing waits on it.
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
