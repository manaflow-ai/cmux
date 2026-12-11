import XCTest

/// The Feed's All view lists every event in time order, open asks included, and an ask that is
/// answered keeps its place (Aziz, 2026-11-29: no pinned Needs you group). Real touches on mock
/// data: the question (1 minute old) is the newest event, then a reply (4 minutes), then an open
/// permission (7 minutes). Declining the question, which has no event of its own chat beside it
/// to fold with, leaves the rows in the same order. Before, the open permission was pinned above
/// the newer reply, and the declined question dropped below it.
final class FeedAskTimeOrderUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testOpenAsksSitAtTheirTimeAndAnAnswerMovesNoRow() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on", "-cmux-mobile-no-restore"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        _ = feedChipsAfterSetup(app)

        let list = app.tables["feed.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 30), "the Feed's table\n\(app.debugDescription)")
        let question = list.cells["feed.row.f-question"]
        let reply = list.cells["feed.row.f-pricing"]
        let permission = list.cells["feed.row.f-permission"]
        XCTAssertTrue(question.waitForExistence(timeout: 10), "the question row\n\(app.debugDescription)")
        XCTAssertTrue(reply.waitForExistence(timeout: 5), "the reply row\n\(app.debugDescription)")
        XCTAssertLessThan(question.frame.minY, reply.frame.minY, "the question (newest) is above the reply")
        attach(app, "top")

        // Decline the question (its swipe action): it closes where it is.
        let questionTop = question.frame.minY
        question.swipeLeft()
        let decline = list.buttons["Decline"]
        XCTAssertTrue(decline.waitForExistence(timeout: 5), "the question's Decline swipe action\n\(app.debugDescription)")
        attach(app, "decline-swipe")
        decline.tap()
        let closed = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: decline)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed, "the swipe action closes")
        // The table's updates settle with no row moved: only the card shrinks in place.
        let settled = expectation(for: NSPredicate { _, _ in question.exists && abs(question.frame.minY - questionTop) < 1 },
                                  evaluatedWith: nil)
        let stayed = XCTWaiter.wait(for: [settled], timeout: 10) == .completed
        attach(app, "declined")
        XCTAssertTrue(stayed, "the declined question stays at the top, at \(questionTop), got \(question.frame.minY)\n\(app.debugDescription)")
        XCTAssertTrue(reply.exists, "the reply is still on screen under the question\n\(app.debugDescription)")
        XCTAssertLessThan(question.frame.minY, reply.frame.minY, "the declined question is still above the reply")

        // The open permission is older than the reply: below it, not pinned above it.
        revealRow(permission, in: list)
        XCTAssertTrue(permission.exists, "the permission row\n\(app.debugDescription)")
        XCTAssertTrue(reply.exists, "the newer reply is on screen with the permission\n\(app.debugDescription)")
        attach(app, "open-permission")
        XCTAssertLessThan(reply.frame.minY, permission.frame.minY, "the open permission is below the newer reply")
    }

    /// Scrolls the list with slow swipes until `cell` starts in its upper part.
    @MainActor private func revealRow(_ cell: XCUIElement, in list: XCUIElement) {
        for _ in 0..<12 {
            let top = list.frame.minY + 100, limit = list.frame.minY + list.frame.height * 0.6
            if cell.exists, cell.frame.minY >= top, cell.frame.minY <= limit { return }
            if cell.exists, cell.frame.minY < top { list.swipeDown(velocity: .slow) } else { list.swipeUp(velocity: .slow) }
        }
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
