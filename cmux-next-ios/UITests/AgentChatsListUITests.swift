import XCTest

/// The Mac's Agent Chats, the screen's own SwiftUI `List` (inset grouped), in its DEBUG gallery
/// (`-cmux-mobile-paged-screen agentchats:SCENARIO`, `AgentChatsGallery`): the first page of chats
/// with Show Older Chats at its end, which reads the next page; a failed older page (an alert, then
/// Show Older Chats reads it again); a page that repeats a chat; the empty state and a pull to
/// refresh on it; and the rows following the Mac while the list is open (CHATS-LIVE). Each step
/// attaches a screenshot.
final class AgentChatsListUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testAgentChatsShowOlderChatsReadsTheNextPage() {
        let app = launch("agentchats:pages")
        XCTAssertTrue(row(app, "chat-0").waitForExistence(timeout: 10), "no chats")
        attach(app, "agentchats-first-page")
        let more = app.buttons["agentChats.more"]
        for _ in 0..<12 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(more.isHittable, "no Show Older Chats after the first page")
        XCTAssertFalse(row(app, "chat-20").exists, "a chat past the first page before Show Older Chats")
        attach(app, "agentchats-show-older")
        more.tap()
        XCTAssertTrue(row(app, "chat-20").waitForExistence(timeout: 10), "Show Older Chats did not read the next page")
        // The third page ends the list: no button after it.
        for _ in 0..<12 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(more.isHittable, "no Show Older Chats after the second page")
        more.tap()
        let last = row(app, "chat-59")
        for _ in 0..<20 where !(last.exists && last.isHittable) { list(app).swipeUp(velocity: .fast) }
        XCTAssertTrue(last.waitForExistence(timeout: 10), "the last chat did not show")
        XCTAssertFalse(more.exists, "Show Older Chats after the last page")
        attach(app, "agentchats-end")
    }

    /// An older page that fails says so (an alert); Show Older Chats stays and reads it again.
    @MainActor func testAgentChatsOlderPageFailsThenShowOlderChatsAgain() {
        let app = launch("agentchats:edgefail")
        XCTAssertTrue(row(app, "chat-0").waitForExistence(timeout: 10), "no chats")
        let more = app.buttons["agentChats.more"]
        for _ in 0..<12 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        more.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "a failed older page said nothing")
        attach(app, "agentchats-older-failed")
        alert.buttons["OK"].tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5), "Show Older Chats went after a failure")
        more.tap()
        XCTAssertTrue(row(app, "chat-20").waitForExistence(timeout: 10), "Show Older Chats did not read the page again")
        attach(app, "agentchats-older-recovered")
    }

    /// While an older page is read, Show Older Chats spins and can't be tapped again.
    @MainActor func testAgentChatsShowOlderChatsSpinsWhileReading() {
        let app = launch("agentchats:stall")
        XCTAssertTrue(row(app, "chat-0").waitForExistence(timeout: 10), "no chats")
        let more = app.buttons["agentChats.more"]
        for _ in 0..<12 where !(more.exists && more.isHittable) { list(app).swipeUp(velocity: .fast) }
        more.tap()
        waitFor("Show Older Chats to wait", timeout: 5) { !more.isEnabled }
        attach(app, "agentchats-older-loading")
    }

    @MainActor func testAgentChatsPageWithARepeatedChatShowsItOnce() {
        let app = launch("agentchats:dupes")
        XCTAssertTrue(row(app, "chat-0").waitForExistence(timeout: 10), "no chats")
        XCTAssertEqual(app.buttons.matching(identifier: "agentChats.row.chat-3").count, 1,
                       "a chat the page repeats is listed twice")
        XCTAssertEqual(app.state, .runningForeground, "the app crashed on a repeated id")
        attach(app, "agentchats-repeated-id")
    }

    /// An empty list still refreshes: pulling down on its empty state reads again.
    @MainActor func testAgentChatsEmptyListPullsToRefresh() {
        let app = launch("agentchats:emptythenone")
        let empty = app.staticTexts["No Agent Chats"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10), "no empty state")
        attach(app, "agentchats-empty")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 360)))
        XCTAssertTrue(row(app, "chat-0").waitForExistence(timeout: 10), "pulling the empty list did not refresh it")
        attach(app, "agentchats-empty-after-pull")
    }

    /// CHATS-LIVE: a chat that starts working shows its Working dot, then Needs you, without a
    /// pull; a chat started on the Mac shows at the top.
    @MainActor func testAgentChatsFollowsTheMacWhileOpen() {
        let app = launch("agentchats:live")
        let first = row(app, "chat-0")
        XCTAssertTrue(first.waitForExistence(timeout: 10), "no chats")
        attach(app, "agentchats-live-before")
        app.buttons["agentChats.gallery.work"].tap()
        waitFor("chat-0's Working dot", timeout: 5) { first.label.contains("Working") }
        attach(app, "agentchats-live-working")
        app.buttons["agentChats.gallery.work"].tap()
        waitFor("chat-0's Needs you dot", timeout: 5) { first.label.contains("Needs you") }
        attach(app, "agentchats-live-needs-you")
        app.buttons["agentChats.gallery.new"].tap()
        XCTAssertTrue(row(app, "chat-new-1").waitForExistence(timeout: 10), "a chat started on the Mac did not show")
        attach(app, "agentchats-live-new")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-screen", scene]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor private func list(_ app: XCUIApplication) -> XCUIElement { app.collectionViews["agentChats.list"] }
    @MainActor private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["agentChats.row.\(id)"]
    }

    @MainActor
    private func waitFor(_ what: String, timeout: TimeInterval, _ condition: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: what)], timeout: 0.2)
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
