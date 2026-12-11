import UIKit
import XCTest

/// Aziz, 2026-12-06 (iOS parity row "A background command's end in an agent chat"): once a
/// background command's end that acpmux brings the agent (`bg-done-<task>`) runs as the agent's
/// turn, the Mac draws one line, "Background task finished: <task>" (direct.ts `bgDoneStarted`,
/// BackgroundTurnLine.tsx), and the phone drew acpmux's notice as an incoming card from acpmux,
/// "[notice from acpmux] Background command finished: …" and the command's tail.
///
/// Scene `agent-bg-done-ran` (DemoDriver+LinkNotices.swift): the Claude tab read by a real
/// `AcpmuxHub` from an in-app acpmux channel, four such ends after the person's own turn:
/// - acknowledged ("Noted."): the line alone, the reply under it until a tap opens it;
/// - failed with exit 1 and answered: the line says so with its exit, and the reply draws;
/// - finished with its exit not verified, acknowledged: its own words, never "failed";
/// - still running: the line, nothing under it.
/// Each test saves a frame; on the tree before the fix it shows the four cards from acpmux.
///
/// Scene `agent-bg-done-live`: the chat idle, then a failed end and one whose exit is not verified
/// run straight into it, live, through the same hub (the blocker on #75737: on an ios-live pair the
/// notice first rose from the composer as the person's own bubble for 50 to 400 ms).
final class BackgroundTaskLineUITests: XCTestCase {
    static let finished = "Background task finished: Run the link bench"
    static let failed = "Background task failed: Run the Swift tests · Exit 1"
    static let unverified = "Background task finished, exit not verified: Run the simulator UI tests"
    static let running = "Background task finished: Lint the Swift sources"
    static let failureReply = "Two tests fail in"
    static let liveFailed = "Background task failed: Run the unit tests · Exit 2"
    static let liveUnverified = "Background task finished, exit not verified: Run the link bench"

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testBackgroundTaskEndsDrawAsTheMacsLineLight() throws { try lines(dark: false) }
    @MainActor func testBackgroundTaskEndsDrawAsTheMacsLineDark() throws { try lines(dark: true) }
    @MainActor func testBackgroundTaskEndsDrawAsTheMacsLineLargestText() throws { try lines(dark: false, large: true) }
    @MainActor func testBackgroundTaskEndsDrawAsTheMacsLineLargestTextDark() throws { try lines(dark: true, large: true) }
    @MainActor func testAnEndIntoAnIdleChatIsItsLineFromItsFirstFrameLight() throws { try live(dark: false) }
    @MainActor func testAnEndIntoAnIdleChatIsItsLineFromItsFirstFrameDark() throws { try live(dark: true) }

    @MainActor private func live(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launch(dark: dark, large: false, scene: "agent-bg-done-live")
        defer { app.terminate() }
        let any = { (format: String, text: String) in app.descendants(matching: .any).matching(NSPredicate(format: format, text)).firstMatch }
        let idle = any("label CONTAINS %@", "I'll tell you when they end")
        XCTAssertTrue(idle.waitForExistence(timeout: 40), "\(look): the chat shows the person's turn, ended\n\(app.debugDescription)")
        let failed = any("label == %@", Self.liveFailed), unverified = any("label == %@", Self.liveUnverified)
        XCTAssertFalse(failed.exists, "\(look): the scene's first end came before the chat was idle on screen")
        shot(app, "bg-task-live-\(look)-1-idle")
        // acpmux's words, as the person's bubble or anywhere else.
        let notice = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "notice from acpmux", "Background command finished")).firstMatch
        var noticeDrew = false
        // Read the screen as often as the accessibility tree answers until `line` shows.
        func arrives(_ line: XCUIElement, within seconds: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if notice.exists { noticeDrew = true }
                if line.exists { return true }
            }
            return line.exists
        }
        XCTAssertTrue(arrives(failed, within: 20), "\(look): the failed end is its line\n\(app.debugDescription)")
        XCTAssertTrue(any("label CONTAINS %@", "Two unit tests fail in").waitForExistence(timeout: 10),
                      "\(look): the agent's answer to the failure draws under its line")
        pause(0.6)
        shot(app, "bg-task-live-\(look)-2-failed")
        XCTAssertTrue(arrives(unverified, within: 20), "\(look): the end whose exit is not verified is its line\n\(app.debugDescription)")
        // Its "Noted." folds under it once the turn ends: the line opens, closed.
        let folded = expectation(for: NSPredicate(format: "value == %@", "Collapsed"), evaluatedWith: unverified)
        wait(for: [folded], timeout: 10)
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Noted.")).count, 0,
                       "\(look): an acknowledgement draws nothing under its line")
        pause(0.6)
        shot(app, "bg-task-live-\(look)-3-unverified")
        XCTAssertFalse(noticeDrew || notice.exists, "\(look): acpmux's notice drew in the chat while an end arrived\n\(notice.debugDescription)")
    }

    @MainActor private func lines(dark: Bool, large: Bool = false) throws {
        let look = (dark ? "dark" : "light") + (large ? "-largest-text" : "")
        let app = launch(dark: dark, large: large)
        defer { app.terminate() }
        let line = { (text: String) in app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch }
        // The chat's newest rows: the running end, as its line or (before the fix) acpmux's card.
        let newest = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR label CONTAINS %@", Self.running, "Background command finished")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 40), "\(look): the chat shows its newest turn\n\(app.debugDescription)")
        pause(1.0) // the chat settles on its newest rows
        shot(app, "bg-task-line-\(look)-1-bottom")
        XCTAssertTrue(line(Self.running).exists, "\(look): the running end is its line\n\(app.debugDescription)")
        // No card from acpmux, and none of the notice's words, anywhere in the chat.
        for words in ["[notice from", "Background command finished", "notice from acpmux", "the last lines of its output"] {
            let card = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
            XCTAssertFalse(card.exists, "\(look): acpmux's notice (\"\(words)\") draws in the chat\n\(card.debugDescription)")
        }
        // Up the chat from its newest rows: each line as it scrolls past (the list keeps only the
        // rows near the screen, so at the largest text one line can be gone before the next shows).
        let failure = line(Self.failed), unverified = line(Self.unverified), finished = line(Self.finished)
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", Self.failureReply)).firstMatch
        var sawFailure = false, sawUnverified = false, sawReply = false, replyUnderLine: Bool?
        let chat = app.collectionViews.firstMatch
        // The top bar is translucent over the chat: a line partly under it is "hittable" yet a tap
        // lands on the bar. Scroll until the whole line is below the bar's bottom edge.
        let bar = app.windows.firstMatch.frame.minY + app.windows.firstMatch.frame.height * 0.16
        for step in 0..<12 {
            sawUnverified = sawUnverified || unverified.exists
            sawFailure = sawFailure || failure.exists
            sawReply = sawReply || reply.exists
            if failure.exists, reply.exists, replyUnderLine == nil { replyUnderLine = failure.frame.minY < reply.frame.minY }
            if finished.exists, finished.isHittable, finished.frame.minY > bar { break }
            guard chat.exists, step < 11 else { break }
            chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                .press(forDuration: 0.05, thenDragTo: chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)))
            pause(0.6)
        }
        XCTAssertTrue(sawUnverified, "\(look): an end whose exit is not verified says so, never \"failed\"")
        XCTAssertTrue(sawFailure, "\(look): the failed end says so, with its exit\n\(app.debugDescription)")
        XCTAssertTrue(sawReply, "\(look): the agent's answer to a failure draws under its line")
        XCTAssertNotEqual(replyUnderLine, false, "\(look): the line heads the answer")
        XCTAssertTrue(finished.exists, "\(look): an acknowledged end is its line\n\(app.debugDescription)")
        XCTAssertGreaterThan(finished.frame.minY, bar, "\(look): the line is clear of the top bar before the tap")
        pause(0.6)
        shot(app, "bg-task-line-\(look)-2-top")
        // Its "Noted." is under the line, closed: one "Noted." shows nowhere until it opens.
        let noted = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Noted."))
        XCTAssertEqual(noted.count, 0, "\(look): an acknowledgement draws nothing under its line")
        guard finished.exists else { return }
        finished.tap()
        let opened = noted.firstMatch
        XCTAssertTrue(opened.waitForExistence(timeout: 5), "\(look): a tap on the line opens the turn's reply under it")
        if opened.exists {
            XCTAssertLessThan(finished.frame.minY, opened.frame.minY, "\(look): the reply opens under the line")
        }
        XCTAssertEqual(finished.value as? String, "Expanded", "\(look): the opened line says so")
        pause(0.8)
        shot(app, "bg-task-line-\(look)-3-opened")
    }

    @MainActor private func launch(dark: Bool, large: Bool, scene: String = "agent-bg-done-ran") -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", scene]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds) // test: lets the page draw
    }
}
