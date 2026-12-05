import XCTest

/// cmux#74478, Austin on his iPhone: chats not opened lately "never load: they show 'Connecting to
/// <Mac>…' and hang forever". Opens an existing chat whose first read is never answered
/// (`-cmux-mobile-demo stuck-history-chat`: it answers only when the chat reads again). Past the
/// shared quiet bound (10 s) the loading state says so in one quiet line and reads the chat again on
/// its own, with no Try Again to tap, and the history lands. Before, the spinner stayed forever.
final class AgentChatLoadingRetryUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAStuckChatReadsAgainOnItsOwnAndLoads() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "stuck-history-chat"]
        app.launch()
        defer { app.terminate() }

        let loading = app.descendants(matching: .any)["agentChat.loadingHistory"]
        XCTAssertTrue(loading.waitForExistence(timeout: 30), "the existing chat opens on its loading state\n\(app.debugDescription)")
        attach(app, "00-loading")
        XCTAssertFalse(app.buttons["Try Again"].exists, "no Try Again to tap")

        // Frames across the quiet bound (the evidence video is made of these); the waits only pace them.
        let reply = app.buttons["agentChat.composer.collapsed"]
        for frame in 1...30 where !reply.exists {
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pace")], timeout: 0.5)
            XCTAssertFalse(app.buttons["Try Again"].exists, "no Try Again at frame \(frame)")
            attach(app, String(format: "frame-%02d", frame))
        }
        XCTAssertTrue(reply.waitForExistence(timeout: 20), "the chat reads again on its own and its history lands\n\(app.debugDescription)")
        XCTAssertFalse(loading.exists, "the loading state leaves once the history is in")
        attach(app, "after-history")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
