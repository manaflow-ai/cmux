import XCTest

/// Aziz, 2026-12-07: "swiping teams sidebar doesnt work when chief tab is focused". The Chief tab's root is
/// the main Chief's conversation (2026-12-06), and the team drawer's swipe was turned off there so a
/// rightward drag on a message would reply to it. The drawer now shares the swipe with the conversation
/// (TeamDrawerSwipe):
///
/// - a swipe from the left edge opens Teams, even over a message;
/// - a swipe that starts on empty space (beside a message, or an empty conversation) opens Teams;
/// - a swipe on a message still replies to it, and never opens Teams;
/// - a leftward drag still shows the send times, and never opens Teams;
/// - a swipe on the message box is the text's: Teams stays shut;
/// - with the keyboard up, the swipe (and the Teams button) open Teams and lower the keyboard;
/// - a Chief pushed over the root still goes back on the edge swipe, and never opens Teams;
/// - the Workspaces root still opens Teams on a swipe.
///
/// Each step runs in light and in dark, attaches a screenshot, and prints `SWIPEMARK` lines (wall-clock
/// seconds) so the run's video can be cut per step. Mock data; no network.
final class ChiefTeamsSwipeUITests: XCTestCase {
    override func setUp() {
        // A failed step still runs the rest, so a broken build shows every step that broke.
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    // MARK: Opens Teams

    /// From the left edge, over Chief's own message: Teams opens, the message does not reply.
    @MainActor
    func testEdgeSwipeOverAMessageOpensTeams() {
        for look in Self.looks {
            let app = launch(look: look)
            let row = message(6, in: app)
            step("edge-over-message", look) {
                drag(app, from: CGPoint(x: 2, y: row.frame.midY), by: 300)
                XCTAssertTrue(teamsOpens(app), "\(look): an edge swipe over Chief's message opens Teams\n\(app.debugDescription)")
                XCTAssertFalse(replyThread(app).exists, "\(look): the edge swipe does not reply")
                attach(app, "edge-over-message-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    /// From empty space beside a message (left of my short message): Teams opens.
    @MainActor
    func testSwipeOnEmptySpaceBesideAMessageOpensTeams() {
        for look in Self.looks {
            let app = launch(look: look)
            let row = message(7, in: app)
            step("empty-beside-message", look) {
                drag(app, from: CGPoint(x: app.frame.width * 0.2, y: row.frame.midY), by: 250)
                XCTAssertTrue(teamsOpens(app), "\(look): a swipe on empty space opens Teams\n\(app.debugDescription)")
                XCTAssertFalse(replyThread(app).exists, "\(look): the swipe on empty space does not reply")
                attach(app, "empty-beside-message-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    /// An empty conversation (a Chief nobody wrote to yet): a swipe across the middle opens Teams.
    @MainActor
    func testSwipeOnAnEmptyConversationOpensTeams() {
        for look in Self.looks {
            let app = launch(look: look, demo: "chief-empty")
            pause(1)
            step("empty-conversation", look) {
                drag(app, from: CGPoint(x: app.frame.width * 0.25, y: app.frame.height * 0.45), by: 250)
                XCTAssertTrue(teamsOpens(app), "\(look): a swipe on an empty conversation opens Teams\n\(app.debugDescription)")
                attach(app, "empty-conversation-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    /// The Teams button opens Teams (as before).
    @MainActor
    func testTeamsButtonOpensTeams() {
        for look in Self.looks {
            let app = launch(look: look)
            step("teams-button", look) {
                app.buttons["chief.teams"].firstMatch.tap()
                XCTAssertTrue(teamsOpens(app), "\(look): the Teams button opens Teams\n\(app.debugDescription)")
                attach(app, "teams-button-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    // MARK: The conversation keeps its own drags

    /// A rightward drag on Chief's message and on mine replies to it, and Teams stays shut.
    @MainActor
    func testSwipeOnAMessageStillReplies() {
        for look in Self.looks {
            let app = launch(look: look)
            for (number, outgoing) in [(6, false), (7, true)] {
                let row = message(number, in: app)
                step("reply-\(outgoing ? "mine" : "chief")", look) {
                    let start = row.coordinate(withNormalizedOffset: CGVector(dx: outgoing ? 0.88 : 0.3, dy: 0.5))
                    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 150, dy: 0)),
                                withVelocity: .default, thenHoldForDuration: 0.1)
                    XCTAssertTrue(replyThread(app).waitForExistence(timeout: 4),
                                  "\(look): a swipe on message \(number) replies to it\n\(app.debugDescription)")
                    XCTAssertFalse(teamsOpen(app), "\(look): the reply swipe on message \(number) does not open Teams")
                    attach(app, "reply-\(outgoing ? "mine" : "chief")-\(look)")
                }
                let close = app.buttons["conversation.header.trailing"].firstMatch
                if replyThread(app).exists, close.exists, close.label == "Close" {
                    close.tap()
                    _ = replyThread(app).waitForNonExistence(timeout: 5)
                }
                if teamsOpen(app) { closeTeams(app) }
            }
            app.terminate()
        }
    }

    /// A leftward drag shows the send times (held, in the video) and never opens Teams or replies.
    @MainActor
    func testLeftwardDragShowsSendTimesNotTeams() {
        for look in Self.looks {
            let app = launch(look: look)
            let row = message(6, in: app)
            step("leftward-times", look) {
                let start = app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: app.frame.width * 0.85, dy: row.frame.midY))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -150, dy: 0)),
                            withVelocity: .slow, thenHoldForDuration: 0.8)
                pause(0.5)
                XCTAssertFalse(teamsOpen(app), "\(look): a leftward drag does not open Teams\n\(app.debugDescription)")
                XCTAssertFalse(replyThread(app).exists, "\(look): a leftward drag does not reply")
                XCTAssertTrue(app.buttons["chief.teams"].firstMatch.isHittable, "\(look): the conversation stays")
                attach(app, "leftward-times-\(look)")
            }
            app.terminate()
        }
    }

    /// A swipe that starts on the message box is the text's: Teams stays shut.
    @MainActor
    func testSwipeOnTheMessageBoxLeavesTeamsShut() {
        for look in Self.looks {
            let app = launch(look: look)
            let field = app.textViews["conversation.composer.text"].firstMatch
            step("message-box", look) {
                drag(app, from: CGPoint(x: field.frame.minX + 12, y: field.frame.midY), by: 200)
                pause(0.5)
                XCTAssertFalse(teamsOpen(app), "\(look): a swipe on the message box does not open Teams\n\(app.debugDescription)")
                attach(app, "message-box-\(look)")
            }
            if teamsOpen(app) { closeTeams(app) }
            app.terminate()
        }
    }

    // MARK: The keyboard

    /// With the keyboard up, a swipe on empty space opens Teams and the keyboard goes down; the Teams
    /// button does the same.
    @MainActor
    func testKeyboardUpSwipeAndButtonOpenTeamsAndLowerTheKeyboard() {
        for look in Self.looks {
            let app = launch(look: look)
            raiseKeyboard(app, look)
            step("keyboard-swipe", look) {
                // Beside my short "🙌 thanks", just above Chief's last message and the keyboard.
                let row = message(7, in: app)
                drag(app, from: CGPoint(x: app.frame.width * 0.2, y: row.frame.midY), by: 250)
                XCTAssertTrue(teamsOpens(app), "\(look): with the keyboard up, a swipe opens Teams\n\(app.debugDescription)")
                XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                              "\(look): the keyboard goes down as Teams opens by a swipe")
                attach(app, "keyboard-swipe-\(look)")
            }
            closeTeams(app)
            raiseKeyboard(app, look)
            step("keyboard-button", look) {
                app.buttons["chief.teams"].firstMatch.tap()
                XCTAssertTrue(teamsOpens(app), "\(look): with the keyboard up, the Teams button opens Teams\n\(app.debugDescription)")
                XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                              "\(look): the keyboard goes down as Teams opens by the button")
                attach(app, "keyboard-button-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    // MARK: Pushed screens and the other tabs

    /// Chief's info page pushed over the root (the header's name): the edge swipe goes back to the
    /// conversation, and a swipe across it never opens Teams. The page is pushed on the tab's stack
    /// without a path entry, so the drawer finds it by the navigation under the finger.
    @MainActor
    func testPushedInfoPageGoesBackOnTheEdgeSwipe() {
        for look in Self.looks {
            let app = launch(look: look)
            pushInfo(app, look)
            step("info-edge-back", look) {
                drag(app, from: CGPoint(x: 1, y: app.frame.height * 0.5), by: app.frame.width * 0.85, velocity: .fast)
                XCTAssertTrue(rootShows(app), "\(look): the edge swipe goes back to the Chief root\n\(app.debugDescription)")
                pause(0.5)
                XCTAssertFalse(teamsOpen(app), "\(look): the back swipe does not open Teams")
                attach(app, "info-edge-back-\(look)")
            }
            pushInfo(app, look)
            step("info-mid-swipe", look) {
                drag(app, from: CGPoint(x: app.frame.width * 0.3, y: app.frame.height * 0.6), by: 220)
                pause(0.8)
                XCTAssertFalse(teamsOpen(app), "\(look): a swipe across the pushed info page does not open Teams\n\(app.debugDescription)")
                attach(app, "info-mid-swipe-\(look)")
            }
            app.terminate()
        }
    }

    /// Another Chief pushed over the root (the "…" menu's Reviewer): the edge swipe goes back to the root,
    /// and a swipe across it never opens Teams.
    @MainActor
    func testPushedChiefGoesBackOnTheEdgeSwipe() {
        for look in Self.looks {
            let app = launch(look: look, demo: "new-message-mac-only")
            pushReviewer(app, look)
            step("pushed-edge-back", look) {
                drag(app, from: CGPoint(x: 1, y: app.frame.height * 0.5), by: app.frame.width * 0.85, velocity: .fast)
                XCTAssertTrue(rootShows(app), "\(look): the edge swipe goes back to the Chief root\n\(app.debugDescription)")
                pause(0.5)
                XCTAssertFalse(teamsOpen(app), "\(look): the back swipe does not open Teams")
                attach(app, "pushed-edge-back-\(look)")
            }
            pushReviewer(app, look)
            step("pushed-mid-swipe", look) {
                drag(app, from: CGPoint(x: app.frame.width * 0.3, y: app.frame.height * 0.35), by: 220)
                pause(0.8)
                XCTAssertFalse(teamsOpen(app), "\(look): a swipe across a pushed Chief does not open Teams\n\(app.debugDescription)")
                attach(app, "pushed-mid-swipe-\(look)")
            }
            app.terminate()
        }
    }

    /// The Workspaces root still opens Teams on a swipe.
    @MainActor
    func testWorkspacesRootSwipeStillOpensTeams() {
        for look in Self.looks {
            let app = launch(look: look, tab: "workspaces")
            pause(2)
            step("workspaces-swipe", look) {
                drag(app, from: CGPoint(x: app.frame.width * 0.25, y: app.frame.height * 0.45), by: 250)
                XCTAssertTrue(teamsOpens(app), "\(look): a swipe on the Workspaces root opens Teams\n\(app.debugDescription)")
                attach(app, "workspaces-swipe-\(look)")
            }
            closeTeams(app)
            app.terminate()
        }
    }

    // MARK: Helpers

    private static let looks = ["light", "dark"]

    /// The Chief tab's root over the mock Chief's seeded history: Chief's messages 1, 3, 5, 6 and 8, mine
    /// 2, 4 and 7 ("🙌 thanks", short), the transcript at its bottom.
    @MainActor
    private func launch(look: String, tab: String = "chief", demo: String? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES"]
        if let demo { app.launchArguments += ["-cmux-mobile-demo", demo] } else { app.launchArguments += ["-cmux-mobile-tab", tab] }
        app.launch()
        app.passFirstRunSetup()
        if tab == "chief" {
            XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 30),
                          "\(look): Chief's message box\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["chief.teams"].firstMatch.waitForExistence(timeout: 10),
                          "\(look): the Chief root's Teams button\n\(app.debugDescription)")
        } else {
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): the tab bar\n\(app.debugDescription)")
        }
        return app
    }

    /// The Chief root on screen: its Teams button, hittable.
    @MainActor
    private func rootShows(_ app: XCUIApplication) -> Bool {
        let teams = app.buttons["chief.teams"].firstMatch
        guard teams.waitForExistence(timeout: 5) else { return false }
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: teams)],
                              timeout: 3) == .completed
    }

    /// Pushes Chief's info page from the header's name and waits for it to cover the root.
    @MainActor
    private func pushInfo(_ app: XCUIApplication, _ look: String) {
        let name = app.buttons["conversation.header.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10), "\(look): the header's name\n\(app.debugDescription)")
        name.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.settings"].firstMatch.waitForExistence(timeout: 10),
                      "\(look): Chief's info page\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["chief.teams"].firstMatch.waitForNonExistence(timeout: 5), "\(look): the info page covers the root")
        pause(0.8)
    }

    /// Pushes the Mac's Reviewer Chief from the header's "…" menu and waits for it to cover the root.
    @MainActor
    private func pushReviewer(_ app: XCUIApplication, _ look: String) {
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30), "\(look): the header's … button\n\(app.debugDescription)")
        pause(1)
        more.tap()
        let reviewer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reviewer")).firstMatch
        XCTAssertTrue(reviewer.waitForExistence(timeout: 5), "\(look): the menu's Reviewer\n\(app.debugDescription)")
        reviewer.tap()
        XCTAssertTrue(app.buttons["chief.teams"].firstMatch.waitForNonExistence(timeout: 10),
                      "\(look): Reviewer opens over Chief\n\(app.debugDescription)")
        pause(1.5)
    }

    @MainActor
    private func message(_ number: Int, in app: XCUIApplication) -> XCUIElement {
        let cell = app.cells["conversation.message.msg_local_\(number)"].firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 15), "message \(number)\n\(app.debugDescription)")
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: cell)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, "message \(number) on screen\n\(app.debugDescription)")
        return cell
    }

    /// A rightward drag from `point` (app coordinates) across `distance` points, held still at its end.
    @MainActor
    private func drag(_ app: XCUIApplication, from point: CGPoint, by distance: CGFloat, velocity: XCUIGestureVelocity = .default) {
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                    withVelocity: velocity, thenHoldForDuration: velocity == .fast ? 0 : 0.1)
    }

    /// The open drawer's Add team button, on screen.
    @MainActor
    private func teamsOpen(_ app: XCUIApplication) -> Bool {
        let add = app.buttons["Add team"].firstMatch
        return add.exists && add.isHittable
    }

    @MainActor
    private func teamsOpens(_ app: XCUIApplication) -> Bool {
        let add = app.buttons["Add team"].firstMatch
        guard add.waitForExistence(timeout: 4) else { return false }
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: add)
        return XCTWaiter.wait(for: [hittable], timeout: 3) == .completed
    }

    /// Taps the card's uncovered strip (the scrim) when Teams is open, and waits for it to close.
    @MainActor
    private func closeTeams(_ app: XCUIApplication) {
        guard app.buttons["Add team"].firstMatch.exists else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        _ = app.buttons["Add team"].firstMatch.waitForNonExistence(timeout: 5)
        pause(0.5)
    }

    @MainActor
    private func replyThread(_ app: XCUIApplication) -> XCUIElement {
        app.otherElements["conversation.replyThread"].firstMatch
    }

    @MainActor
    private func raiseKeyboard(_ app: XCUIApplication, _ look: String) {
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the message box\n\(app.debugDescription)")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        pause(0.8)
    }

    /// One step, between `SWIPEMARK` lines the run's video is cut by.
    @MainActor
    private func step(_ name: String, _ look: String, _ body: () -> Void) {
        print("SWIPEMARK step=\(name)-\(look) event=start t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        body()
        pause(0.6)
        print("SWIPEMARK step=\(name)-\(look) event=end t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
