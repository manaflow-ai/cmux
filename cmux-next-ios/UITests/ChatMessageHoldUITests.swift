import XCTest

/// Aziz, 2026-12-10: "in chatgpt agent messages are select text by default, while user sent messages
/// are context menu as default with select text as an option."
///
/// - An agent's message: a hold selects the word under the finger in place (the stand-in text view
///   `chat.inPlaceSelection`, with handles) and shows the edit menu (Copy, Look Up, Share). No menu
///   lifts the row. Math, which the web renderer draws, is selected whole with Copy and Share.
/// - The person's own message: a hold lifts the bubble into its menu, under the message's time:
///   Copy, Select Text, Edit and Resend, Share. Select Text selects the whole message in place, with
///   handles and the edit menu; a tap elsewhere or a scroll ends it.
///
/// Copy is checked by what the app pastes: the test runner writes a marker to the pasteboard, the
/// row's Copy replaces it, and the composer's Paste puts the pasteboard in the field. The runner never
/// reads the pasteboard itself: text the app copied makes iOS ask "Runner would like to paste from
/// cmux", and the runner, blocked on its own read, cannot answer (ChiefComposerCaretUITests). Light and
/// dark; each state is attached as a screenshot.
final class ChatMessageHoldUITests: XCTestCase {
    static let prompt = "Check the relay timings for the link"
    static let marker = "pasteboard-before-copy"

    override func setUp() {
        continueAfterFailure = false
    }

    /// A hold on an agent's answer selects text in place with the edit menu's Copy, and lifts no menu.
    @MainActor
    func testAgentMessageHoldSelectsText() {
        for mode in ["light", "dark"] {
            let app = launchChat(mode)
            defer { app.terminate() }
            let answer = onScreen(app, "Sure. I looked at the README")
            XCTAssertTrue(answer.exists, "\(mode): the answer is on screen\n\(app.debugDescription)")
            UIPasteboard.general.string = Self.marker
            let count = UIPasteboard.general.changeCount
            answer.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.3)).press(forDuration: 1.0)
            let selection = app.textViews["chat.inPlaceSelection"]
            XCTAssertTrue(selection.waitForExistence(timeout: 5), "\(mode): a hold on the answer selects in place\n\(app.debugDescription)")
            let copy = editMenuItem(app, "Copy")
            XCTAssertTrue(copy.waitForExistence(timeout: 5), "\(mode): the edit menu offers Copy\n\(app.debugDescription)")
            assertNoMessageMenu(app, mode)
            let word = selection.label
            XCTAssertFalse(word.isEmpty, "\(mode): a word is selected, as a range")
            attach(app, "agent-\(mode)-1-selected")
            copy.tap()
            XCTAssertGreaterThan(UIPasteboard.general.changeCount, count, "\(mode): Copy wrote the pasteboard")
            dismissSelection(app)
            let pasted = pasteInComposer(app)
            XCTAssertEqual(pasted, word, "\(mode): Copy copied the selected word")
            attach(app, "agent-\(mode)-2-pasted")
        }
    }

    /// A hold on the person's message opens its menu (no in-place selection); Copy copies the
    /// message; Select Text selects all of it in place, with the edit menu's Copy; a scroll and a tap
    /// elsewhere end it.
    @MainActor
    func testUserMessageHoldShowsMenuWithSelectText() {
        for mode in ["light", "dark"] {
            let app = launchChat(mode)
            defer { app.terminate() }
            let selection = app.textViews["chat.inPlaceSelection"]

            // The menu, and its Copy.
            var bubble = onScreen(app, Self.prompt, exact: true)
            XCTAssertTrue(bubble.exists, "\(mode): the sent message is on screen\n\(app.debugDescription)")
            bubble.press(forDuration: 1.0)
            XCTAssertTrue(app.buttons["Select Text"].firstMatch.waitForExistence(timeout: 5),
                          "\(mode): a hold on the sent message opens its menu\n\(app.debugDescription)")
            // The menu's Copy: the one in the menu's column, not an answer's action row's.
            let selectRow = app.buttons["Select Text"].firstMatch.frame
            let copy = app.buttons.matching(NSPredicate(format: "label == 'Copy'")).allElementsBoundByIndex
                .first { abs($0.frame.midX - selectRow.midX) < 60 && $0.frame.maxY <= selectRow.minY + 1 } ?? app.buttons["Copy"].firstMatch
            for row in ["Select Text", "Edit and Resend", "Share"] {
                XCTAssertTrue(app.buttons[row].firstMatch.exists, "\(mode): the menu has \(row)\n\(app.debugDescription)")
            }
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Today, '")).firstMatch.exists,
                          "\(mode): the menu is headed by the message's time\n\(app.debugDescription)")
            XCTAssertFalse(selection.exists, "\(mode): the hold selected no text")
            attach(app, "user-\(mode)-1-menu")
            UIPasteboard.general.string = Self.marker
            var count = UIPasteboard.general.changeCount
            copy.tap()
            XCTAssertTrue(waitFor { !app.buttons["Select Text"].exists }, "\(mode): the menu closes")
            XCTAssertGreaterThan(UIPasteboard.general.changeCount, count, "\(mode): Copy wrote the pasteboard")
            XCTAssertEqual(pasteInComposer(app), Self.prompt, "\(mode): the menu's Copy copied the message")

            // Select Text: all of the message selected in place, with the edit menu.
            bubble = onScreen(app, Self.prompt, exact: true)
            bubble.press(forDuration: 1.0)
            let select = app.buttons["Select Text"].firstMatch
            XCTAssertTrue(select.waitForExistence(timeout: 5), "\(mode): the menu's Select Text\n\(app.debugDescription)")
            select.tap()
            XCTAssertTrue(selection.waitForExistence(timeout: 5), "\(mode): Select Text selects in place\n\(app.debugDescription)")
            XCTAssertTrue(waitFor { selection.label == Self.prompt }, "\(mode): all of the message is selected: '\(selection.label)'")
            let menuCopy = editMenuItem(app, "Copy")
            XCTAssertTrue(menuCopy.waitForExistence(timeout: 5), "\(mode): the selection's edit menu offers Copy\n\(app.debugDescription)")
            XCTAssertFalse(app.buttons["Select Text"].exists, "\(mode): the message's menu is gone")
            attach(app, "user-\(mode)-2-select-text")
            UIPasteboard.general.string = Self.marker
            count = UIPasteboard.general.changeCount
            menuCopy.tap()
            XCTAssertGreaterThan(UIPasteboard.general.changeCount, count, "\(mode): the selection's Copy wrote the pasteboard")
            attach(app, "user-\(mode)-3-copied")

            // A scroll ends it.
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 80)))
            XCTAssertTrue(waitFor { !selection.exists }, "\(mode): a scroll ends Select Text\n\(app.debugDescription)")
            XCTAssertEqual(pasteInComposer(app), Self.prompt, "\(mode): the selection's Copy copied the message")

            // A tap elsewhere ends it.
            bubble = onScreen(app, Self.prompt, exact: true)
            bubble.press(forDuration: 1.0)
            XCTAssertTrue(app.buttons["Select Text"].firstMatch.waitForExistence(timeout: 5), "\(mode): the menu again\n\(app.debugDescription)")
            app.buttons["Select Text"].firstMatch.tap()
            XCTAssertTrue(selection.waitForExistence(timeout: 5), "\(mode): Select Text again\n\(app.debugDescription)")
            dismissSelection(app)
            XCTAssertTrue(waitFor { !selection.exists }, "\(mode): a tap elsewhere ends Select Text\n\(app.debugDescription)")
            attach(app, "user-\(mode)-4-ended")
        }
    }

    /// Math, drawn by the web renderer: a hold selects the block whole, with Copy (its source) and
    /// Share. The rich turn's answer has a paragraph with inline math.
    @MainActor
    func testMathHoldSelectsTheBlock() {
        for mode in ["light", "dark"] {
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", mode,
                                    "-cmux-mobile-demo", "kbd-chat-empty"]
            app.launch()
            defer { app.terminate() }
            send(app, "Add a transport switch")
            let allow = app.buttons["Allow once"].firstMatch
            if allow.waitForExistence(timeout: 45) { allow.tap() }
            let webRTC = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'WebRTC'")).firstMatch
            if webRTC.waitForExistence(timeout: 45) {
                webRTC.tap()
                let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Settings → Connection")).firstMatch
                XCTAssertTrue(connection.waitForExistence(timeout: 10), "\(mode): the question's second page\n\(app.debugDescription)")
                connection.tap()
                let answer = app.buttons["Answer"].firstMatch
                XCTAssertTrue(answer.waitForExistence(timeout: 5), "\(mode): the question's Answer\n\(app.debugDescription)")
                // A tap while the page still settles can miss: tap until the card is answered.
                for _ in 0..<4 where answer.exists {
                    answer.tap()
                    _ = waitFor(timeout: 3) { !answer.exists }
                }
            }
            waitForTurnEnd(app, mode)
            closeKeyboard(app)
            let math = onScreen(app, "redial cost")
            XCTAssertTrue(math.exists, "\(mode): the paragraph with math is on screen\n\(app.debugDescription)")
            UIPasteboard.general.string = Self.marker
            let count = UIPasteboard.general.changeCount
            math.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(forDuration: 1.0)
            let copy = editMenuItem(app, "Copy")
            XCTAssertTrue(copy.waitForExistence(timeout: 5), "\(mode): a hold on math offers Copy\n\(app.debugDescription)")
            XCTAssertTrue(editMenuItem(app, "Share").exists, "\(mode): and Share\n\(app.debugDescription)")
            assertNoMessageMenu(app, mode)
            attach(app, "math-\(mode)-1-selected")
            copy.tap()
            XCTAssertGreaterThan(UIPasteboard.general.changeCount, count, "\(mode): Copy wrote the pasteboard")
            let pasted = pasteInComposer(app) ?? ""
            XCTAssertTrue(pasted.hasPrefix("The redial cost is dominated by the handshake") && pasted.contains("$p$"),
                          "\(mode): Copy copied the paragraph's source: '\(pasted)'")
            attach(app, "math-\(mode)-2-pasted")
        }
    }

    // MARK: Helpers

    /// The demo's idle chat with history, after the person sent `prompt` and its short turn ended.
    @MainActor
    private func launchChat(_ mode: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", mode,
                                "-cmux-mobile-demo", "disclosure-chat"]
        app.launch()
        XCTAssertTrue(app.navigationBars.buttons["More"].firstMatch.waitForExistence(timeout: 30), "the pushed agent chat opens\n\(app.debugDescription)")
        send(app, Self.prompt)
        waitForTurnEnd(app, mode)
        closeKeyboard(app)
        attach(app, "chat-\(mode)")
        return app
    }

    @MainActor
    private func send(_ app: XCUIApplication, _ text: String) {
        let field = focusComposer(app)
        field.typeText(text)
        app.buttons["Send"].firstMatch.tap()
    }

    @MainActor
    private func waitForTurnEnd(_ app: XCUIApplication, _ mode: String) {
        let stop = app.buttons["Stop"].firstMatch
        _ = stop.waitForExistence(timeout: 5)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: stop)
        XCTAssertEqual(XCTWaiter().wait(for: [ended], timeout: 90), .completed, "\(mode): the turn ends\n\(app.debugDescription)")
    }

    @MainActor
    private func focusComposer(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["chat.composer.field"]
        if !field.exists {
            let bar = app.buttons["agentChat.composer.collapsed"]
            XCTAssertTrue(bar.waitForExistence(timeout: 20), "the composer bar\n\(app.debugDescription)")
            bar.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer opens\n\(app.debugDescription)")
        for _ in 0..<5 where !hasFocus(field) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        XCTAssertTrue(hasFocus(field), "the composer takes focus\n\(app.debugDescription)")
        return field
    }

    @MainActor
    private func hasFocus(_ field: XCUIElement) -> Bool { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true }

    /// What the composer's Paste puts in the empty field: the pasteboard, read by the app on the
    /// person's Paste. The field is emptied again and the keyboard closed after.
    @MainActor
    private func pasteInComposer(_ app: XCUIApplication) -> String? {
        let field = focusComposer(app)
        clear(field)
        let item = app.menuItems["Paste"]
        field.tap()
        if !item.waitForExistence(timeout: 4) {
            field.tap()
            _ = item.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(item.exists, "the composer's edit menu offers Paste\n\(app.debugDescription)")
        item.tap()
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != ''"), object: field)], timeout: 3)
        let value = field.value as? String
        attach(app, "pasted")
        clear(field)
        closeKeyboard(app)
        return value
    }

    @MainActor
    private func clear(_ field: XCUIElement) {
        guard let value = field.value as? String, !value.isEmpty else { return }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count + 2))
    }

    /// Closes the keyboard with a tap in the transcript's trailing gutter (no row's text or tap
    /// region there).
    @MainActor
    private func closeKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.firstMatch.exists else { return }
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars.firstMatch.frame.maxY
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.maxX - 8, dy: top + 60)).tap()
        _ = waitFor(timeout: 3) { !app.keyboards.firstMatch.exists }
    }

    /// The element whose label begins with (or is) `text`, scrolled fully on screen.
    @MainActor
    private func onScreen(_ app: XCUIApplication, _ text: String, exact: Bool = false) -> XCUIElement {
        let format = exact ? "label == %@" : "label CONTAINS %@"
        let element = app.descendants(matching: .any).matching(NSPredicate(format: format, text)).firstMatch
        let window = app.windows.firstMatch
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        func visible() -> Bool { element.exists && element.frame.minY > barBottom + 8 && element.frame.maxY < window.frame.maxY - 140 }
        for _ in 0..<12 where !visible() {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let up = element.exists && element.frame.minY < barBottom + 8
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: (element.exists && !up) ? -140 : 140)))
            Thread.sleep(forTimeInterval: 0.4)
        }
        return element
    }

    /// An edit menu row (a menu item, or a button on runtimes that draw the menu's rows as buttons).
    @MainActor
    private func editMenuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND (elementType == %d OR elementType == %d)", title,
            XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue
        )).firstMatch
    }

    /// No message menu lifted: none of its rows shows.
    @MainActor
    private func assertNoMessageMenu(_ app: XCUIApplication, _ mode: String) {
        for row in ["Select Text", "Edit and Resend", "Copy as Markdown"] {
            XCTAssertFalse(app.buttons[row].exists, "\(mode): no message menu: \(row) does not show\n\(app.debugDescription)")
        }
    }

    /// A tap in the transcript's trailing gutter, away from the selection and its menu.
    @MainActor
    private func dismissSelection(_ app: XCUIApplication) {
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars.firstMatch.frame.maxY + 24
        let bottom = window.maxY - 140
        let held = app.textViews["chat.inPlaceSelection"].exists ? app.textViews["chat.inPlaceSelection"].frame : CGRect(x: 0, y: window.midY, width: 0, height: 0)
        let y = [held.maxY + 100, held.minY - 100].first { $0 > top && $0 < bottom } ?? (top + bottom) / 2
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.maxX - 10, dy: y)).tap()
        _ = waitFor(timeout: 3) { !app.textViews["chat.inPlaceSelection"].exists }
    }

    private func waitFor(timeout: TimeInterval = 5, _ check: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if check() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return check()
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
