import UIKit
import XCTest

/// Aziz, 2026-12-05, on his phone's agent chat (photo: the pill under the title read "reconnecting
/// to the Mac", and three "[notice from acpmux · WARN] Background…" chips with a clock and an X sat
/// over the composer): "reconnecting to mac should start with capital R".
///
/// - The chat's catch-up read timed out, and its top toast said the link's lower-case status-line
///   fragment on its own. Said on its own it is the line: "Reconnecting to Demo Mac…", and every
///   other link failure the chat says starts with a capital too ("Demo Mac is offline").
/// - The chips were background commands' ends that acpmux sends the agent (`bg-done-<task>`),
///   waiting behind the running turn. The Mac draws none while they wait (direct.ts
///   `bgDoneNotice`); nor does the phone. The person's own queued message still shows.
///
/// Scenes (DemoDriver+LinkNotices.swift): the Claude tab read by a real `AcpmuxHub` from an in-app
/// acpmux channel. Each test saves a frame of what it checks; on the tree before the fix the first
/// frame shows the lower-case line and the chips.
final class LinkNoticeCopyUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testTimedOutChatSaysReconnectingWithACapitalLight() throws { try timeout(dark: false) }
    @MainActor func testTimedOutChatSaysReconnectingWithACapitalDark() throws { try timeout(dark: true) }
    @MainActor func testTimedOutChatSaysReconnectingWithACapitalLargestText() throws { try timeout(dark: false, large: true) }
    @MainActor func testTimedOutChatSaysReconnectingWithACapitalLargestTextDark() throws { try timeout(dark: true, large: true) }
    @MainActor func testOfflineMacLineStartsWithACapitalLight() throws { try offline(dark: false) }
    @MainActor func testOfflineMacLineStartsWithACapitalDark() throws { try offline(dark: true) }
    @MainActor func testBackgroundCommandEndsAreNoQueuedMessagesLight() throws { try backgroundEnds(dark: false) }
    @MainActor func testBackgroundCommandEndsAreNoQueuedMessagesDark() throws { try backgroundEnds(dark: true) }
    @MainActor func testBackgroundCommandEndsAreNoQueuedMessagesLargestText() throws { try backgroundEnds(dark: false, large: true) }

    // MARK: The chat's top toast

    @MainActor private func timeout(dark: Bool, large: Bool = false) throws {
        let look = Self.look(dark: dark, large: large)
        try toast("agent-link-timeout", says: "Reconnecting to Demo Mac…", look: "timeout-\(look)", dark: dark, large: large)
    }

    @MainActor private func offline(dark: Bool) throws {
        let look = Self.look(dark: dark, large: false)
        try toast("agent-link-offline", says: "Demo Mac is offline", look: "offline-\(look)", dark: dark, large: false)
    }

    /// The chat's top toast says `line`, starting with a capital; the link's lower-case fragment
    /// ("reconnecting to the Mac", "the Mac is offline") never shows. A swipe up dismisses it.
    @MainActor private func toast(_ scene: String, says line: String, look: String, dark: Bool, large: Bool) throws {
        let app = launch(scene, dark: dark, large: large)
        defer { app.terminate() }
        // These scenes fail a read. A refused send has its own clientError toast.
        let note = app.descendants(matching: .any)["agentChat.loadFailure"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 40), "\(look): the chat's top toast shows\n\(app.debugDescription)")
        pause(0.8) // the toast fades in: its frame shows it settled
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let before = field.frame
        shot(app, "link-notice-\(look)-1-toast")
        let said = app.staticTexts.matching(NSPredicate(format: "label == %@", line)).firstMatch
        XCTAssertTrue(said.exists, "\(look): the toast says \"\(line)\"\n\(note.debugDescription)")
        for fragment in ["reconnecting to the Mac", "the Mac is offline", "the connection to the Mac failed"] {
            let lower = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
            XCTAssertFalse(lower.exists, "\(look): the lower-case fragment \"\(fragment)\" shows on its own\n\(lower.debugDescription)")
        }
        let words = note.staticTexts.firstMatch.exists ? note.staticTexts.firstMatch.label : note.label
        XCTAssertTrue(words.first?.isUppercase == true || words.hasPrefix("Demo Mac"),
                      "\(look): the toast starts with a capital: \"\(words)\"")
        // Under the page's top bar, in the screen's top third (the chat's notices are its top toast).
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(note.frame.minY, window.minY + window.height / 3, "\(look): the notice is the top toast")
        note.swipeUp()
        XCTAssertTrue(gone(note, within: 5), "\(look): a swipe up dismisses it")
        pause(0.8)
        XCTAssertEqual(field.frame.minY, before.minY, accuracy: 1, "\(look): dismissing the notice moved the draft")
        XCTAssertEqual(field.frame.width, before.width, accuracy: 1, "\(look): dismissing the notice resized the draft")
        shot(app, "link-notice-\(look)-2-dismissed")
    }

    // MARK: Queued rows

    /// Three background commands' ends wait behind the running turn, and one message of the
    /// person's: only the person's shows over the composer.
    @MainActor private func backgroundEnds(dark: Bool, large: Bool = false) throws {
        let look = Self.look(dark: dark, large: large)
        let app = launch("agent-bg-done", dark: dark, large: large)
        defer { app.terminate() }
        let mine = app.staticTexts.matching(NSPredicate(format: "label == %@", "Then open a PR with the numbers.")).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 40), "\(look): the person's queued message shows\n\(app.debugDescription)")
        pause(1.0) // the queue's rows animate in
        shot(app, "bg-done-\(look)-1-queue")
        let notices = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "[notice from"))
        XCTAssertEqual(notices.count, 0, "\(look): no background command's end shows as a queued message\n\(app.debugDescription)")
        let removes = app.buttons.matching(NSPredicate(format: "label == %@", "Remove queued message"))
        XCTAssertEqual(removes.count, 1, "\(look): one queued row, the person's")
        // The person's row is still theirs: over the composer, with its X.
        let composer = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["chat.composer.field", "agentChat.composer.collapsed"])).firstMatch
        if composer.exists {
            XCTAssertLessThanOrEqual(mine.frame.maxY, composer.frame.minY + 0.5, "\(look): the queued row sits over the composer")
        }
    }

    // MARK: Launch and frames

    static func look(dark: Bool, large: Bool) -> String { (dark ? "dark" : "light") + (large ? "-largest-text" : "") }

    @MainActor private func launch(_ demo: String, dark: Bool, large: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        return app
    }

    @MainActor private func gone(_ element: XCUIElement, within seconds: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: seconds) == .completed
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
