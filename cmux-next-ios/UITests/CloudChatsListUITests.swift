import XCTest

/// A Cloud machine's chats, the screen's own SwiftUI `List`, in their DEBUG gallery
/// (`-cmux-mobile-paged-screen cloudchats:SCENARIO`, `CloudChatsGallery`): the newest page of chats
/// with Show Older Chats at its end, which adds a page; the end of the list with no button; and the
/// connecting, connect failed (Retry) and empty states. Each step attaches a screenshot.
final class CloudChatsListUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A machine that has not answered shows the wait (which machine, through which Mac), no list.
    @MainActor func testCloudChatsConnecting() {
        let app = launch("cloudchats:connecting")
        XCTAssertTrue(app.navigationBars["Build Box"].waitForExistence(timeout: 10), "the screen did not open")
        XCTAssertTrue(app.descendants(matching: .any)["cloudChats.connecting"].waitForExistence(timeout: 5), "no wait state")
        XCTAssertFalse(list(app).exists, "a list drew before the machine answered")
        attach(app, "cloudchats-connecting")
    }

    /// A failed connect says why, with Retry, which connects again.
    @MainActor func testCloudChatsConnectFailureThenRetry() {
        let app = launch("cloudchats:connectfail")
        let failed = app.descendants(matching: .any)["cloudChats.connectFailed"]
        XCTAssertTrue(failed.waitForExistence(timeout: 10), "no connect failure state")
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.exists, "the failure offers no Retry")
        attach(app, "cloudchats-connect-failed")
        retry.tap()
        XCTAssertTrue(row(app, 0).waitForExistence(timeout: 20), "Retry did not connect again")
        attach(app, "cloudchats-connect-recovered")
    }

    @MainActor func testCloudChatsEmpty() {
        let app = launch("cloudchats:empty")
        XCTAssertTrue(app.descendants(matching: .any)["cloudChats.list.empty"].waitForExistence(timeout: 10)
                      || app.staticTexts["No chats"].exists, "no empty state")
        XCTAssertFalse(app.buttons["cloudChats.more"].exists, "Show Older Chats on an empty list")
        attach(app, "cloudchats-empty")
    }

    /// The newest 100 chats, then Show Older Chats, which adds the next 100.
    @MainActor func testCloudChatsShowOlderChatsAddsAPage() {
        let app = launch("cloudchats:fast")
        XCTAssertTrue(row(app, 0).waitForExistence(timeout: 10), "no chats")
        attach(app, "cloudchats-top")
        let more = app.buttons["cloudChats.more"]
        for _ in 0..<30 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(more.isHittable, "no Show Older Chats at the end of the first page")
        XCTAssertTrue(row(app, 99).exists, "the first page's last chat is not above Show Older Chats")
        XCTAssertFalse(row(app, 100).exists, "a chat past the first page before Show Older Chats")
        attach(app, "cloudchats-show-older")
        more.tap()
        XCTAssertTrue(row(app, 100).waitForExistence(timeout: 5), "Show Older Chats did not add the next page")
        attach(app, "cloudchats-older-page")
    }

    /// 150 chats: after one Show Older Chats the list ends, with no button.
    @MainActor func testCloudChatsEndOfList() {
        let app = launch("cloudchats:end")
        XCTAssertTrue(row(app, 0).waitForExistence(timeout: 10), "no chats")
        let more = app.buttons["cloudChats.more"]
        for _ in 0..<30 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(more.isHittable, "no Show Older Chats")
        more.tap()
        let last = row(app, 149)
        for _ in 0..<30 where !(last.exists && last.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(last.waitForExistence(timeout: 5), "the last chat did not show")
        XCTAssertFalse(app.buttons["cloudChats.more"].exists, "Show Older Chats after the last chat")
        attach(app, "cloudchats-end")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-screen", scene, "-cmux-mobile-paged-lab-clean"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor private func list(_ app: XCUIApplication) -> XCUIElement { app.collectionViews["cloudChats.list"] }
    @MainActor private func row(_ app: XCUIApplication, _ n: Int) -> XCUIElement {
        app.descendants(matching: .any)["cloudChats.row.cc-\(n)"]
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
