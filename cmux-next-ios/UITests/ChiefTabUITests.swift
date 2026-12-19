import XCTest

/// The Chief tab (Aziz, 2026-12-06: "home tab on iOS will turn into Chief and it will simply be a
/// single conversation of the main chief"). The first tab is Chief, never Home; its root is the main
/// Chief's conversation with the tab bar under it; a message typed there sends; what stands between
/// the person and Chief (the link to the Mac, no Mac on the team, Chief not started there) is the
/// screen's top toast, with the conversation still there; and the header's "…" menu opens New
/// Message. Mock data; each state is attached as a screenshot.
final class ChiefTabUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: The tab

    /// The first tab button says "Chief", and no tab says "Home".
    @MainActor
    func testFirstTabIsChiefAndHomeIsGone() {
        let app = launch()
        defer { app.terminate() }
        guard let bar = waitForRootTabBar(app, timeout: 30), let first = bar.buttons.first else {
            return XCTFail("the tab bar and its first button\n\(app.debugDescription)")
        }
        XCTAssertEqual(first.label, "Chief", "the first tab is Chief")
        XCTAssertTrue(bar.button("Chief")?.isSelected == true, "a launch with no tab named shows the Chief tab")
        XCTAssertNil(bar.button("Home"), "no Home tab")
        attach(app, "chief-tab-bar")
    }

    /// A launch with no tab named lands in the main Chief's conversation: its message box and the
    /// root's Teams button (nothing is pushed over it), with the tab bar.
    @MainActor
    func testLaunchWithNoTabLandsInTheConversation() {
        let app = launch()
        defer { app.terminate() }
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 30),
                      "the main Chief's message box\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.waitForExistence(timeout: 10),
                      "the Chief tab's root (its Teams button)\n\(app.debugDescription)")
        XCTAssertNotNil(app.rootTabBar(), "the root keeps the tab bar; \(geometry(app))")
        pause(1)
        attach(app, "chief-launch-no-tab")
        assertMessageBoxClearsTheTabBar(app)
    }

    /// A message typed on the root sends: it shows in the transcript, and the mock Chief answers below it.
    @MainActor
    func testTypeAndSendOnTheRoot() {
        let app = launch(["-cmux-mobile-tab", "chief"])
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the message box\n\(app.debugDescription)")
        // A message is judged by itself, never by a count of cells (only the rows on screen are cells).
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        _ = messages.firstMatch.waitForExistence(timeout: 10)
        let draft = "Chief tab check: hello"
        field.tap()
        field.typeText(draft)
        attach(app, "chief-root-draft")
        let send = app.buttons["conversation.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "the Send button\n\(app.debugDescription)")
        XCTAssertTrue(send.isEnabled, "Send is enabled with a draft")
        send.tap()
        // Consent was given at launch; if a build still asks, agree, so the send goes through.
        let agree = app.alerts.buttons["Agree and Send"].firstMatch
        if agree.waitForExistence(timeout: 2) { agree.tap() }
        let mine = messages.matching(NSPredicate(format: "label CONTAINS %@", draft)).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "the sent message shows\n\(app.debugDescription)")
        attach(app, "chief-root-sent")
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.exists,
                      "the send stays on the root: nothing is pushed over it")
        // The mock Chief reads, types, then replies within a few seconds: a message from Chief below the one sent.
        let fromChief = messages.matching(NSPredicate(format: "label BEGINSWITH %@", "Chief"))
        let replied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard mine.exists else { return false }
            let sentBottom = mine.frame.maxY
            return fromChief.allElementsBoundByIndex.contains { $0.exists && $0.frame.minY >= sentBottom - 1 }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replied], timeout: 20), .completed, "Chief's reply shows after the send\n\(app.debugDescription)")
        attach(app, "chief-root-reply")
    }

    /// Regression for the Chief send-flight/inset race from the iPhone recording. The sent bubble
    /// must stay at its drawn screen position while the keyboard/composer is dismissed and shown
    /// again. The old controller-coordinate overlay dropped with the inset and then moved again
    /// when the keyboard returned.
    @MainActor
    func testChiefSentBubbleStaysAnchoredDuringKeyboardInsetHandoff() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-tab", "chief", "-cmux-mobile-chief-send-flight-probe"], look: look)
            let field = app.textViews["conversation.composer.text"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): Chief composer\n\(app.debugDescription)")
            field.tap()
            field.typeText("keep this bubble anchored")
            let send = app.buttons["conversation.composer.send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5), "\(look): Chief Send\n\(app.debugDescription)")
            send.tap()
            // Capture the overlay before waiting for the real row. The flight is deliberately
            // short, and the row appears immediately while its bubble copy is still in flight.
            let flight = app.descendants(matching: .any)["conversation.send-flight"].firstMatch
            XCTAssertTrue(flight.waitForExistence(timeout: 2), "\(look): active Chief send flight\n\(app.debugDescription)")
            let mine = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "conversation.message.", "keep this bubble anchored")).firstMatch
            XCTAssertTrue(mine.waitForExistence(timeout: 10), "\(look): sent Chief bubble\n\(app.debugDescription)")
            let beforeDismiss = flight.frame.minY
            let rowBeforeDismiss = mine.frame.minY
            attach(app, "chief-send-\(look)-before-dismiss")
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.40))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.995))
            from.press(forDuration: 0.01, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
            XCTAssertTrue(flight.exists, "\(look): send flight should overlap the inset handoff\n\(app.debugDescription)")
            let afterDismiss = flight.frame.minY
            let rowAfterDismiss = mine.frame.minY
            attach(app, "chief-send-\(look)-after-dismiss")
            // The bubble may travel with the interactive dismissal. Its drawn copy must never
            // separate from the hidden row it is flying toward.
            XCTAssertLessThan(abs((afterDismiss - beforeDismiss) - (rowAfterDismiss - rowBeforeDismiss)), 24,
                              "\(look): active Chief bubble diverged from its row by \((afterDismiss - beforeDismiss) - (rowAfterDismiss - rowBeforeDismiss)) pt during keyboard dismissal\n\(app.debugDescription)")
            app.terminate()
        }
    }

    /// The root in light and in dark.
    @MainActor
    func testRootLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-tab", "chief"], look: look)
            XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 30),
                          "\(look): the root\n\(app.debugDescription)")
            pause(2)
            attach(app, "chief-root-\(look)")
            if UIDevice.current.userInterfaceIdiom == .pad {
                // The short fixture has a service label and a date above its first bubble.
                // Extra safe area from an empty question bar used to push all three down.
                let name = app.buttons["conversation.header.name"].firstMatch
                let message = NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message.")
                let first = app.cells.matching(message).firstMatch
                XCTAssertTrue(name.exists && first.exists)
                XCTAssertLessThan(first.frame.minY - name.frame.maxY, 128, "The first message should follow the header")
            }
            app.terminate()
        }
    }

    // MARK: The top toast

    /// The focused Mac offline: the app's connection toast ("Offline · Retry") at the top, and the
    /// conversation and its message box stay under it.
    @MainActor
    func testMacOfflineShowsTheToastAndKeepsTheComposer() {
        let app = launch(["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "mac-offline"])
        defer { app.terminate() }
        let retry = app.buttons["connection.retry"].firstMatch
        let words = app.staticTexts.matching(NSPredicate(format: "label == %@", "Offline")).firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 30), "the toast's Retry\n\(app.debugDescription)")
        XCTAssertTrue(words.waitForExistence(timeout: 5), "the toast says Offline\n\(app.debugDescription)")
        XCTAssertLessThan(words.frame.midY, app.frame.height / 3, "the toast is at the top (\(words.frame))")
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.exists, "the message box stays under the toast\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.exists, "the root stays")
        pause(1)
        attach(app, "chief-mac-offline")
    }

    /// No Mac on the team: the toast says to connect one, and its Set Up goes to Workspaces (Connect your Mac).
    @MainActor
    func testNoMacShowsConnectAndSetUpGoesToWorkspaces() {
        let app = launch(["-cmux-mobile-demo", "chief-no-mac"])
        defer { app.terminate() }
        let notice = app.descendants(matching: .any)["chief.noMac"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 30), "the no-Mac toast\n\(app.debugDescription)")
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.exists, "the conversation stays under it")
        pause(1)
        attach(app, "chief-no-mac")
        let setUp = app.buttons["chief.noMac.setUp"].firstMatch
        XCTAssertTrue(setUp.waitForExistence(timeout: 5), "the toast's Set Up\n\(app.debugDescription)")
        setUp.tap()
        XCTAssertTrue(waitForSelectedTab(app, "Workspaces", timeout: 10), "Set Up selects the Workspaces tab; \(geometry(app))")
        pause(1)
        attach(app, "chief-no-mac-set-up-workspaces")
    }

    /// A linked Mac whose Chief did not start: the toast says why (with Try Again), the conversation stays.
    @MainActor
    func testChiefUnavailableShowsTheToast() {
        let app = launch(["-cmux-mobile-demo", "chief-unavailable"])
        defer { app.terminate() }
        let notice = app.descendants(matching: .any)["chief.unavailable"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 30), "the Chief-unavailable toast\n\(app.debugDescription)")
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.exists, "the conversation stays under it")
        pause(1)
        attach(app, "chief-unavailable")
        // Chief has not answered, so the store has no conversation yet: the header still names
        // Chief, and the Teams circle has no empty count beside its glyph.
        let name = app.buttons["conversation.header.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5), "the header's name\n\(app.debugDescription)")
        XCTAssertEqual(name.label, "Chief", "the header names Chief before Chief answers")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let gap = notice.frame.minY - name.frame.maxY
            XCTAssertLessThan(gap, 36, "The toast should sit directly below Chief")
            XCTAssertGreaterThan(notice.frame.minY, name.frame.midY, "The toast should clear the name")
        }
        let teams = app.buttons["chief.teams"].firstMatch
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(teams.exists && more.exists, "the header's two circles\n\(app.debugDescription)")
        // Both are the navigation bar's items (the system bar carries them, so a push morphs them), on
        // the bar's side margins.
        assertHeaderCirclesSitOnTheirMargins(app, leading: teams.frame, trailing: more.frame)
        assertMessageBoxClearsTheTabBar(app)
    }

    /// A Chief nobody has written to yet: the conversation's start and the message box, the header
    /// naming Chief, and no keyboard raised by itself over the tab bar (the app opens on this screen).
    @MainActor
    func testEmptyChiefOpensWithoutTheKeyboard() {
        let app = launch(["-cmux-mobile-demo", "chief-empty"])
        defer { app.terminate() }
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 30),
                      "the empty Chief's message box\n\(app.debugDescription)")
        pause(3)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard nobody asked for\n\(app.debugDescription)")
        XCTAssertTrue(tabElement(app, "Workspaces").isHittable, "the tab bar stays usable; \(geometry(app))")
        XCTAssertEqual(app.buttons["conversation.header.name"].firstMatch.label, "Chief", "the header names Chief")
        attach(app, "chief-empty")
        assertMessageBoxClearsTheTabBar(app)
    }

    // MARK: The message box on every display

    /// Chief's message box is on screen wherever the system puts the tab bar: inside the window,
    /// hittable, and clear of the bar. On iPhone Duo's cover display the bar is a side bar whose
    /// frame starts at the window's top; the root took it for a bottom bar and lifted the message
    /// box above the window's top edge, off screen (2026-12-06).
    @MainActor
    func testMessageBoxIsOnScreenOverAnyTabBar() {
        let app = launch(["-cmux-mobile-demo", "chief-open"])
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.waitForExistence(timeout: 30),
                      "the Chief tab's root\n\(app.debugDescription)")
        pause(2)
        attach(app, "chief-message-box-on-screen")
        attachGeometry(app, "chief-message-box-geometry")
        assertMessageBoxIsOnScreen(app)
    }

    /// The same once the person turns the device: a phone keeps Chief in portrait, a display in the
    /// wide layout (iPhone Duo's inner display) turns, and either way the message box stays on
    /// screen and clear of the bar.
    @MainActor
    func testMessageBoxIsOnScreenTurned() {
        let app = launch(["-cmux-mobile-demo", "chief-open"])
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.waitForExistence(timeout: 30),
                      "the Chief tab's root\n\(app.debugDescription)")
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        attach(app, "chief-message-box-turned")
        attachGeometry(app, "chief-message-box-turned-geometry")
        assertMessageBoxIsOnScreen(app)
    }

    // MARK: The "…" menu

    /// The header's "…" menu: its New Message item opens New Message.
    @MainActor
    func testMenuNewMessageOpensNewMessage() {
        let app = launch(["-cmux-mobile-tab", "chief"])
        defer { app.terminate() }
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30), "the header's … button\n\(app.debugDescription)")
        more.tap()
        let item = app.buttons["New Message"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the menu's New Message\n\(app.debugDescription)")
        attach(app, "chief-menu")
        item.tap()
        XCTAssertTrue(app.textFields["conversation.compose.to"].waitForExistence(timeout: 10), "New Message's To field\n\(app.debugDescription)")
        pause(1)
        attach(app, "chief-new-message")
    }

    /// New Message with the main Chief under To: (the Mac's Chief, with no Cloud Chief) keeps its blank
    /// page: the root under the sheet already draws that conversation, and a second copy would take its
    /// updates. Its send closes the sheet and lands on the root, where the message shows.
    @MainActor
    func testNewMessageToTheMainChiefSendsOnTheRoot() {
        let app = launch(["-cmux-mobile-demo", "new-message-mac-only"])
        defer { app.terminate() }
        XCTAssertTrue(app.openNewMessageFromChief(), "New Message from the Chief tab's menu\n\(app.debugDescription)")
        let to = app.textFields["conversation.compose.to"]
        to.tap()
        let main = app.cells["conversation.compose.suggestion.chief:mac"]
        if !main.waitForExistence(timeout: 5) { to.typeText("Chief") }
        XCTAssertTrue(main.waitForExistence(timeout: 5), "the main Chief's row\n\(app.debugDescription)")
        main.tap()
        pause(1.5)
        XCTAssertFalse(app.descendants(matching: .any)["conversation.compose.existing"].exists,
                       "no second copy of the root's conversation under To:\n\(app.debugDescription)")
        attach(app, "chief-new-message-main-blank")
        let field = app.inNewMessage(.textView, "conversation.composer.text")
        XCTAssertTrue(field.waitForExistence(timeout: 5), "New Message's message field\n\(app.debugDescription)")
        let draft = "Chief tab check: from New Message"
        field.tap()
        field.typeText(draft)
        app.inNewMessage(.button, "conversation.composer.send").tap()
        let agree = app.alerts.buttons["Agree and Send"].firstMatch
        if agree.waitForExistence(timeout: 2) { agree.tap() }
        XCTAssertTrue(to.waitForNonExistence(timeout: 10), "the sheet closes after the send\n\(app.debugDescription)")
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        let mine = messages.matching(NSPredicate(format: "label CONTAINS %@", draft)).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "the message shows on the root\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["chief.teams"].firstMatch.exists,
                      "the send lands on the root: nothing is pushed over it\n\(app.debugDescription)")
        pause(1)
        attach(app, "chief-new-message-main-sent")
    }

    /// The Mac's other Chiefs (subchiefs) and its other conversations stay reachable from the root:
    /// the "…" menu lists the other Chiefs inline and a Conversations submenu, and a pick opens that
    /// conversation over Chief (the Mac's list as New Message's demo seeds it: Builder, Reviewer,
    /// Infra, Design).
    @MainActor
    func testMenuReachesOtherChiefsAndConversations() {
        let app = launch(["-cmux-mobile-demo", "new-message-mac-only"])
        defer { app.terminate() }
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30), "the header's … button\n\(app.debugDescription)")
        pause(2)
        more.tap()
        // Each other Chief carries its last message, so the two Builders can be told apart.
        let reviewer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reviewer")).firstMatch
        XCTAssertTrue(reviewer.waitForExistence(timeout: 5),
                      "the menu lists the Mac's other Chiefs (Reviewer)\n\(app.debugDescription)")
        let builders = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Builder")).allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(builders.count, 2, "the menu lists both of the Mac's Builder Chiefs: \(builders)")
        XCTAssertEqual(Set(builders).count, builders.count, "two Chiefs named Builder read the same: \(builders)")
        let conversations = app.buttons["Conversations"].firstMatch
        XCTAssertTrue(conversations.exists, "the menu's Conversations submenu\n\(app.debugDescription)")
        attach(app, "chief-menu-other-chiefs")
        conversations.tap()
        let design = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Design")).firstMatch
        XCTAssertTrue(design.waitForExistence(timeout: 5), "Conversations lists the Mac's Design channel\n\(app.debugDescription)")
        attach(app, "chief-menu-conversations")
        design.tap()
        // Design opens over the root: its own header (or its spinner while its channel opens).
        let designHeader = app.buttons.matching(identifier: "conversation.header.name")
            .matching(NSPredicate(format: "label == %@", "Design")).firstMatch
        let loading = app.descendants(matching: .any)["home.conversation.loading"].firstMatch
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in designHeader.exists || loading.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed, "Design opens over Chief\n\(app.debugDescription)")
        pause(2)
        attach(app, "chief-conversation-open")
    }

    // MARK: Helpers

    /// The root's message box rests clear of the floating tab bar, not under its glass: above a bar
    /// along the bottom edge (every iPhone), beside a side bar (iPhone Duo's displays).
    @MainActor
    private func assertMessageBoxClearsTheTabBar(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let plus = app.buttons["conversation.composer.plus"].firstMatch
        guard plus.exists, let bar = app.rootTabBar() else {
            XCTFail("the message box and the tab bar; \(geometry(app))\n\(app.debugDescription)", file: file, line: line)
            return
        }
        let buttons = bar.buttons.filter(\.exists).map(\.frame)
        guard bar.frame.width >= bar.frame.height else {
            // A side bar: no control of the message box under the bar or its buttons.
            let glass = buttons.reduce(bar.frame) { $0.union($1) }
            let field = app.textViews["conversation.composer.text"].firstMatch
            for (name, control) in [("the + button", plus), ("the message field", field)] {
                XCTAssertFalse(control.frame.intersects(glass),
                               "\(name) (\(control.frame)) is clear of the side tab bar (\(glass)); \(geometry(app))",
                               file: file, line: line)
            }
            return
        }
        if bar.frame.midY < app.windows.firstMatch.frame.midY {
            // A floating iPad bar sits above the conversation, including its header.
            let glass = buttons.reduce(bar.frame) { $0.union($1) }
            let teams = app.buttons["chief.teams"].firstMatch
            XCTAssertGreaterThanOrEqual(plus.frame.minY, glass.maxY, file: file, line: line)
            XCTAssertGreaterThanOrEqual(teams.frame.midY, glass.maxY, file: file, line: line)
            return
        }
        // The bar's own frame holds its glass; its buttons sit inside it.
        let buttonsTop = buttons.map(\.minY).min() ?? bar.frame.minY
        let tabTop = bar.frame.height > 20 ? min(bar.frame.minY, buttonsTop) : buttonsTop
        let probe = app.descendants(matching: .any)["chief.root.tabBarClearance"].firstMatch
        let measured = probe.exists ? (probe.value as? String ?? "-") : "no probe"
        XCTAssertLessThanOrEqual(plus.frame.maxY, tabTop - 4,
                                 "the message box (\(plus.frame)) rests above the tab bar (\(bar.frame), buttons from \(buttonsTop)); "
                                 + "the root measured \(measured)", file: file, line: line)
    }

    /// The root's message box is on screen: its field and + button inside the window and
    /// hittable, and clear of the tab bar.
    @MainActor
    private func assertMessageBoxIsOnScreen(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        for (name, control) in [("the message field", app.textViews["conversation.composer.text"].firstMatch),
                                ("the + button", app.buttons["conversation.composer.plus"].firstMatch)] {
            XCTAssertTrue(control.waitForExistence(timeout: 10), "\(name)\n\(app.debugDescription)", file: file, line: line)
            XCTAssertTrue(!control.frame.isEmpty && window.insetBy(dx: -0.5, dy: -0.5).contains(control.frame),
                          "\(name) (\(control.frame)) lies inside the window (\(window)); \(geometry(app))", file: file, line: line)
            XCTAssertTrue(control.isHittable, "\(name) takes a tap; \(geometry(app))", file: file, line: line)
        }
        assertMessageBoxClearsTheTabBar(app, file: file, line: line)
    }

    // MARK: The root tab bar, along the bottom or down a side

    /// The root tab bar once it is drawn with its buttons, or nil after `timeout`.
    @MainActor
    private func waitForRootTabBar(_ app: XCUIApplication, timeout: TimeInterval) -> XCUIApplication.RootTabBar? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let bar = app.rootTabBar(), !bar.buttons.isEmpty { return bar }
            pause(0.25)
        } while Date() < deadline
        return nil
    }

    /// Whether the root tab bar's `label` button is the selected one within `timeout`.
    @MainActor
    private func waitForSelectedTab(_ app: XCUIApplication, _ label: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if app.rootTabBar()?.button(label)?.isSelected == true { return true }
            pause(0.25)
        } while Date() < deadline
        return false
    }

    /// The root tab bar's `label` button, on a bar along the bottom or a side bar.
    @MainActor
    private func tabElement(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.rootTabBar()?.button(label) ?? app.tabBars.buttons[label].firstMatch
    }

    // MARK: The header's circles

    /// The header's two circles sit on its side margins, as a navigation bar's items do: the side
    /// with the smaller safe inset shows the plain margin, and the other side sits on
    /// that margin or its own safe inset, whichever is wider. iPhone Duo's side bar is an 84 pt safe
    /// inset on the trailing side, so there the "\u{2026}" circle sits 84 pt in and the Teams circle on
    /// the plain margin; an iPhone in portrait has the same margin on both sides.
    @MainActor
    private func assertHeaderCirclesSitOnTheirMargins(_ app: XCUIApplication, leading: CGRect, trailing: CGRect,
                                                      file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        let leadingMargin = leading.minX - window.minX, trailingMargin = window.maxX - trailing.maxX
        let safe = rootSideInsets(app) ?? (left: 0, right: 0)
        let (plain, other, otherSafe) = safe.left <= safe.right
            ? (leadingMargin, trailingMargin, safe.right) : (trailingMargin, leadingMargin, safe.left)
        let frames = "Teams \(leading), \u{2026} \(trailing), window \(window), safe \(safe)"
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The system reports a 36 pt item inside the glass on iPad mini. Its edge is at
            // 14 pt, but the symbol is centered 32 pt in, just like the Workspaces toolbar.
            let left = leading.midX - window.minX
            let right = window.maxX - trailing.midX
            XCTAssertGreaterThanOrEqual(min(left, right), 32, frames, file: file, line: line)
            XCTAssertEqual(leading.midY, trailing.midY, accuracy: 0.75, frames, file: file, line: line)
        } else {
            XCTAssertGreaterThanOrEqual(plain, 16, "the plain margin is never under 16 pt (\(frames))", file: file, line: line)
        }
        XCTAssertEqual(other, max(plain, otherSafe), accuracy: 0.75,
                       "the other circle sits on the plain margin or its side's safe inset (\(frames))", file: file, line: line)
    }

    /// The root's left and right safe insets, as the root's probe measured them
    /// (`chief.root.tabBarClearance`, "safe=top,left,bottom,right").
    @MainActor
    private func rootSideInsets(_ app: XCUIApplication) -> (left: CGFloat, right: CGFloat)? {
        let probe = app.descendants(matching: .any)["chief.root.tabBarClearance"].firstMatch
        guard probe.exists, let value = probe.value as? String, let start = value.range(of: "safe=") else { return nil }
        let numbers = value[start.upperBound...].prefix { $0 != " " }.split(separator: ",").compactMap { Double($0) }
        guard numbers.count == 4 else { return nil }
        return (left: CGFloat(numbers[1]), right: CGFloat(numbers[3]))
    }

    /// What the root and the shell measured, and the frames a test judges, in one line.
    @MainActor
    private func geometry(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["chief.root.tabBarClearance"].firstMatch
        let shell = app.descendants(matching: .any)["shell.tabbar.probe"].firstMatch
        let bar = app.rootTabBar()
        let buttons = bar?.buttons.filter(\.exists).map { "\($0.label)=\($0.frame)" } ?? []
        let field = app.textViews["conversation.composer.text"].firstMatch
        let plus = app.buttons["conversation.composer.plus"].firstMatch
        return "window=\(app.windows.firstMatch.frame) "
            + "root=[\(probe.exists ? (probe.value as? String ?? "-") : "no probe")] "
            + "shell=[\(shell.exists ? (shell.value as? String ?? "-") : "no probe")] "
            + "tabBar=\(bar.map { "\($0.frame)" } ?? "none") buttons=\(buttons) "
            + "field=\(field.exists ? "\(field.frame)" : "none") plus=\(plus.exists ? "\(plus.frame)" : "none") "
            + "device=\(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "-")"
    }

    @MainActor
    private func attachGeometry(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(string: geometry(app))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func launch(_ arguments: [String] = [], look: String = "light") -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // Chief's AI sharing was agreed to before, so a send goes out at once.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tabbar-probe",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES"]
        app.launchArguments += arguments
        app.launch()
        app.passFirstRunSetup()
        return app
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

extension XCUIApplication {
    /// New Message on the Chief tab: the conversation header's "…" menu, its "New Message" item.
    /// True once New Message's To field shows.
    @MainActor @discardableResult
    func openNewMessageFromChief(timeout: TimeInterval = 30) -> Bool {
        let more = buttons["conversation.header.trailing"].firstMatch
        guard more.waitForExistence(timeout: timeout) else { return false }
        more.tap()
        let item = buttons["New Message"].firstMatch
        guard item.waitForExistence(timeout: 5) else { return false }
        item.tap()
        let to = textFields["conversation.compose.to"]
        guard to.waitForExistence(timeout: 10) else { return false }
        // The sheet has finished rising: its To: field takes touches.
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: to)
        _ = XCTWaiter.wait(for: [settled], timeout: 5)
        return true
    }

    /// New Message's own control (`conversation.composer.*`, under its root `conversation.compose`).
    /// New Message is a page sheet over the Chief root, whose message box keeps the same identifiers
    /// and stays in the window under the sheet, riding the same keyboard to the same place: a query
    /// on the whole app may find the root's.
    @MainActor
    func inNewMessage(_ type: XCUIElement.ElementType, _ identifier: String) -> XCUIElement {
        otherElements["conversation.compose"].descendants(matching: type).matching(identifier: identifier).firstMatch
    }
}
