import XCTest

/// Aziz, 2026-12-06: a chat opened on one short turn; "with just a tiny scroll up a larger page is
/// loaded which also happens to move my scroll position drastically". The chat's list is shorter
/// than the screen, so a finger on it pulls it past its end, and the older page landed during
/// that pull. `-cmux-mobile-demo short-first-page-chat` opens such a chat, and its older page
/// comes seconds after the open. With a real finger: the row the reader looks at stays where
/// the finger left it when the page lands, held down or let go.
final class ChatOlderPageTouchUITests: XCTestCase {
    private static let newestAnswer = "Newest answer: the list ran with 500 rows."

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func open(delay: Int) -> (app: XCUIApplication, newest: XCUIElement, older: XCUIElement) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_EARLIER_DELAY"] = "\(delay)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "short-first-page-chat"]
        app.launch()
        let newest = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", Self.newestAnswer)).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 30), "the chat opens on its newest turn\n\(app.debugDescription)")
        // The end of the long answer right above the newest turn: there once the older page is in.
        let older = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Part 59 of the design")).firstMatch
        return (app, newest, older)
    }

    /// The finger is down, pulling the short list, when the page lands; then it lets go.
    @MainActor
    func testAPageLandingUnderAHeldFingerKeepsTheReadersRow() {
        let (app, newest, older) = open(delay: 8)
        defer { app.terminate() }
        XCTAssertFalse(older.exists, "the older page is not in yet")
        let before = newest.frame
        attach(app, "held-1-open")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let end = start.withOffset(CGVector(dx: 0, dy: 50))
        // Pulled 50 pt down (a scroll up) and held for 12 s: the page lands under the finger.
        start.press(forDuration: 0.2, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 12)
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the list comes to rest")], timeout: 1.5)
        attach(app, "held-2-after")
        XCTAssertTrue(older.exists, "the older page landed while the finger was down\n\(app.debugDescription)")
        XCTAssertTrue(newest.exists, "the row the reader was on is still on screen\n\(app.debugDescription)")
        let moved = newest.frame.minY - before.minY
        // The finger moved it 50 pt at most; nothing else may.
        XCTAssertTrue(moved >= -2 && moved <= 52, "the reader's row moved \(moved) pt (from \(before.minY) to \(newest.frame.minY))")
    }

    /// A small scroll, let go; the page lands after the list has come back to rest.
    @MainActor
    func testAPageLandingAfterASmallScrollKeepsTheReadersRow() {
        let (app, newest, older) = open(delay: 8)
        defer { app.terminate() }
        XCTAssertFalse(older.exists, "the older page is not in yet")
        let before = newest.frame
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 40)))
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the list comes back")], timeout: 1.5)
        let rested = newest.frame
        attach(app, "rest-1-before-page")
        XCTAssertTrue(older.waitForExistence(timeout: 20), "the older page landed\n\(app.debugDescription)")
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the page settles")], timeout: 1)
        attach(app, "rest-2-after-page")
        XCTAssertTrue(newest.exists, "the row the reader was on is still on screen\n\(app.debugDescription)")
        let moved = newest.frame.minY - rested.minY
        XCTAssertTrue(abs(moved) <= 2, "the reader's row moved \(moved) pt as the page landed (open \(before.minY), rested \(rested.minY), after \(newest.frame.minY))")
    }

    /// The page lands while the list springs back from a quick pull.
    @MainActor
    func testAPageLandingDuringTheSpringBackKeepsTheReadersRow() {
        // The page comes 5 s after the open; the pulls repeat across that moment, so one of them
        // is springing back when it lands.
        let (app, newest, older) = open(delay: 5)
        defer { app.terminate() }
        let before = newest.frame
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        var pulls = 0
        while !older.exists, pulls < 40 {
            start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 60)), withVelocity: .fast, thenHoldForDuration: 0)
            pulls += 1
        }
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the list comes to rest")], timeout: 2)
        attach(app, "spring-after")
        XCTAssertTrue(older.exists, "the older page landed\n\(app.debugDescription)")
        XCTAssertTrue(newest.exists, "the row the reader was on is still on screen after \(pulls) pulls\n\(app.debugDescription)")
        let moved = newest.frame.minY - before.minY
        // Each pull is 60 pt; the pulls after the landing scroll the longer list, so the row may be
        // lower by those, never thrown a page away.
        XCTAssertTrue(moved >= -2 && moved <= 200, "the reader's row moved \(moved) pt over \(pulls) pulls")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
