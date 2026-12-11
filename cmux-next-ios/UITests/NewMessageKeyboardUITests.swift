import XCTest

/// New Message's message bar rides the keyboard (Aziz, 2026-12-10, on his iPhone: the keyboard
/// "overtakes the composer" with a name typed in To:). With a name typed, the bar went away while
/// the matches showed, so the keyboard sat where it had been. The bar now stays on the keyboard's
/// top edge in every state: To: focused, a name typed in To: (its matches rest above the bar and
/// scroll under it), the bar's own field focused, back from a picker, and a Chief's conversation
/// under To: with another name typed (the list over it). Real touches and typing, light then dark,
/// on the demo `new-message-many` (New Message from the Chief tab's "…" menu, more than 20 Chiefs).
final class NewMessageKeyboardUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testTheMessageBarSitsAboveTheKeyboard() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                    "-cmux-mobile-demo", "new-message-many", "-cmux-mobile-kbd-pin-trace"]
            app.launch()
            app.passFirstRunSetup(appearTimeout: 6)

            XCTAssertTrue(app.openNewMessageFromChief(), "\(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            let to = app.textFields["conversation.compose.to"]
            let list = app.tables["conversation.compose.suggestions"]
            let keyboard = app.keyboards.firstMatch
            guard to.waitForExistence(timeout: 10), list.waitForExistence(timeout: 5), keyboard.waitForExistence(timeout: 10) else {
                XCTFail("\(look): New Message's To:, list and keyboard\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            pause(1)
            attach("\(look)-1-to-focused")
            assertBarAboveKeyboard(app, keyboard, "\(look), To: focused")

            // A name typed in To:: its matches list, and the bar stays on the keyboard.
            to.typeText("Chief")
            pause(1.2)
            attach("\(look)-2-to-typed")
            assertBarAboveKeyboard(app, keyboard, "\(look), a name typed in To:")
            let chiefs = list.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.compose.suggestion.chief'"))
            XCTAssertGreaterThan(chiefs.count, 0, "\(look): typed matches list")
            // At rest matches show above the bar, and they scroll.
            let barTop = sheetBar(app, .textView, "conversation.composer.text").frame.minY
            XCTAssertFalse(visibleCells(list).filter { $0.minY < barTop }.isEmpty, "\(look): matches show above the bar")
            let firstMatch = chiefs.element(boundBy: 0)
            XCTAssertTrue(firstMatch.exists && firstMatch.isHittable, "\(look): the first match shows before the swipe")
            let before = firstMatch.frame.minY
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach("\(look)-3-to-typed-scrolled")
            XCTAssertTrue(!firstMatch.exists || firstMatch.frame.minY < before - 20,
                          "\(look): the matches scroll (first match at \(firstMatch.frame.minY), was \(before))")
            assertBarAboveKeyboard(app, keyboard, "\(look), matches scrolled")
            // At the end of the list the last match rests above the bar (the list's bottom inset).
            for _ in 0..<4 { list.swipeUp(velocity: .fast) }
            pause(1.5)
            attach("\(look)-3b-to-typed-end")
            let barNow = sheetBar(app, .textView, "conversation.composer.text").frame
            if let last = visibleCells(list).max(by: { $0.maxY < $1.maxY }) {
                XCTAssertLessThanOrEqual(last.maxY, barNow.minY + 2, "\(look): the last match \(last) rests above the bar \(barNow)")
            } else {
                XCTFail("\(look): no match shows at the end of the list")
            }

            // The bar's own field focused: To: keeps its text, the bar stays on the keyboard.
            let field = sheetBar(app, .textView, "conversation.composer.text")
            if field.waitForExistence(timeout: 5), field.isHittable {
                field.tap()
                field.typeText("hello")
                pause(1)
                attach("\(look)-4-composer-focused")
                assertBarAboveKeyboard(app, keyboard, "\(look), the bar's field focused")
                XCTAssertEqual(to.value as? String, "Chief", "\(look): To: keeps the typed name")
            } else {
                XCTFail("\(look): the bar's field takes a tap\n\(app.debugDescription)")
            }

            // The keyboard down (a picker over the sheet takes it): the bar rests at the sheet's bottom.
            let plus = sheetBar(app, .button, "conversation.composer.plus")
            XCTAssertTrue(plus.waitForExistence(timeout: 3) && plus.isHittable, "\(look): the bar's +")
            if plus.exists, plus.isHittable {
                plus.tap()
                let photos = app.descendants(matching: .any)["conversation.apps.photo.on.rectangle"]
                XCTAssertTrue(photos.waitForExistence(timeout: 5), "\(look): the + opens Photos")
                if photos.exists {
                    photos.tap()
                    pause(2.5)
                    attach("\(look)-5-picker-keyboard-down")
                    // The system photo picker runs out of process: its close button (top left, iOS 26
                    // and 27) is not in the app's tree, so the tap goes to its place. (A query for a
                    // "Close" button finds New Message's own X under the picker.)
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.094, dy: 0.165)).tap()
                    let bar = composerBar(app)
                    let back = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: bar)
                    // The picker's dismissal runs longer on iOS 26.5: a swipe while it still runs pulls
                    // New Message itself down.
                    let closed = XCTWaiter.wait(for: [back], timeout: 10) == .completed
                    // The app's keyboard and dock trace across the picker's round trip.
                    attachTrace(app, "\(look)-picker-trace")
                    if !closed {
                        attach("\(look)-5b-picker-closed-bar-hidden")
                        XCTAssertFalse(keyboard.exists && keyboard.frame.height > 0 && bar.exists,
                                       "\(look): back from the picker, the bar is under the keyboard: bar \(bar.frame), keyboard \(keyboard.frame)")
                    }
                    if !closed {
                        // Still up: pull the picker's sheet down by its top edge, as a person closes it.
                        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
                        top.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)),
                                  withVelocity: .fast, thenHoldForDuration: 0)
                    }
                    XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: bar)],
                                                 timeout: 5) == .completed, "\(look): back on New Message\n\(app.debugDescription)")
                    pause(1.5)
                    attach("\(look)-6-back-from-picker")
                    if keyboard.exists, keyboard.frame.height > 0 {
                        assertBarAboveKeyboard(app, keyboard, "\(look), back from the picker")
                    } else {
                        // The keyboard stayed down: the bar rests at the sheet's bottom, on screen.
                        XCTAssertTrue(bar.isHittable, "\(look): the bar shows with the keyboard down")
                        XCTAssertLessThanOrEqual(bar.frame.maxY, app.frame.maxY, "\(look): the bar is on screen")
                        XCTAssertGreaterThan(bar.frame.minY, app.frame.maxY * 0.75, "\(look): the bar rests at the bottom")
                    }
                }
            }

            // A Chief's conversation under To:, then another name typed: the list covers the
            // conversation, and New Message's own bar rides the keyboard over it.
            to.tap()
            to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8))
            pause(1)
            let chief = list.cells["conversation.compose.suggestion.chief:mac"]
            XCTAssertTrue(chief.waitForExistence(timeout: 5) && chief.isHittable, "\(look): the Mac's Chief to pick\n\(app.debugDescription)")
            if chief.exists, chief.isHittable {
                chief.tap()
                let existing = app.descendants(matching: .any)["conversation.compose.existing"]
                XCTAssertTrue(existing.waitForExistence(timeout: 10), "\(look): the Chief's conversation under To:")
                pause(1.2)
                attach("\(look)-7-existing-conversation")
                // The pick moved focus to the conversation's box and folded To: into its names: a tap
                // on the To: capsule opens it for typing again.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.19)).tap()
                let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: to)
                XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed, "\(look): To: takes the keyboard again\n\(app.debugDescription)")
                to.typeText("Chief")
                pause(1.2)
                attach("\(look)-8-existing-then-typed")
                XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "\(look): the keyboard is up")
                assertBarAboveKeyboard(app, keyboard, "\(look), a name typed over a conversation")

                // To: cleared again: no list, so the sheet's bar goes and the conversation's own box
                // rides the keyboard.
                to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
                pause(1.2)
                attach("\(look)-9-existing-cleared")
                let sheetField = sheetBar(app, .textView, "conversation.composer.text")
                XCTAssertFalse(sheetField.exists && sheetField.isHittable, "\(look): the sheet's bar goes with the list")
                let own = existing.descendants(matching: .textView).matching(identifier: "conversation.composer.text").firstMatch
                XCTAssertTrue(own.waitForExistence(timeout: 5) && own.isHittable, "\(look): the conversation's own box shows\n\(app.debugDescription)")
                if own.exists, keyboard.exists {
                    XCTAssertLessThanOrEqual(own.frame.maxY, keyboard.frame.minY + 0.5,
                                             "\(look): the conversation's box \(own.frame) ends above the keyboard \(keyboard.frame)")
                }

                // A draft in the sheet's bar over the conversation, then its last character deleted
                // while the bar's field has the keyboard: the bar stays, and the next key lands in it.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.19)).tap()
                to.typeText("Chief")
                pause(1)
                XCTAssertTrue(sheetField.waitForExistence(timeout: 5) && sheetField.isHittable, "\(look): the bar is back with the list")
                sheetField.tap()
                sheetField.typeText("x")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.19)).tap()
                to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
                pause(1)
                attach("\(look)-10-draft-over-conversation")
                XCTAssertTrue(sheetField.exists && sheetField.isHittable, "\(look): a draft keeps the bar up over the conversation")
                if sheetField.exists, sheetField.isHittable {
                    sheetField.tap()
                    sheetField.typeText(XCUIKeyboardKey.delete.rawValue)
                    pause(1)
                    attach("\(look)-11-draft-deleted-focused")
                    XCTAssertTrue(sheetField.exists && sheetField.isHittable, "\(look): the focused bar stays with its field empty")
                    assertBarAboveKeyboard(app, keyboard, "\(look), the focused bar emptied over a conversation")
                    if sheetField.exists, sheetField.isHittable {
                        sheetField.typeText("y")
                        XCTAssertEqual(sheetField.value as? String, "y", "\(look): the next key lands in the bar's field")
                        sheetField.typeText(XCUIKeyboardKey.delete.rawValue)
                    }
                    // To: takes the keyboard back: the empty bar goes, and the conversation's own box shows.
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.19)).tap()
                    pause(1)
                    attach("\(look)-12-focus-to-conversation")
                    XCTAssertFalse(sheetField.exists && sheetField.isHittable, "\(look): the empty bar goes once its field lets go")
                    XCTAssertTrue(own.exists && own.isHittable, "\(look): the conversation's own box shows again")
                }
            }
            app.terminate()
        }
    }

    /// The message bar (its field, + and the record or send button) lies wholly above the keyboard.
    @MainActor private func assertBarAboveKeyboard(_ app: XCUIApplication, _ keyboard: XCUIElement, _ state: String,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        // The whole bar: its field and its + (the record or send button sits inside the field).
        let parts = [("field", sheetBar(app, .textView, "conversation.composer.text")),
                     ("+", sheetBar(app, .button, "conversation.composer.plus"))]
        guard keyboard.exists, parts.allSatisfy({ $0.1.exists }) else {
            XCTFail("\(state): the message bar (\(parts.map { "\($0.0) \($0.1.exists)" })) and the keyboard (\(keyboard.exists)) are on screen",
                    file: file, line: line)
            return
        }
        for (name, part) in parts {
            XCTAssertTrue(part.isHittable, "\(state): the bar's \(name) takes touches", file: file, line: line)
            XCTAssertGreaterThan(part.frame.height, 20, "\(state): the bar's \(name) has its height", file: file, line: line)
            XCTAssertLessThanOrEqual(part.frame.maxY, keyboard.frame.minY + 0.5,
                                     "\(state): the bar's \(name) \(part.frame) ends above the keyboard \(keyboard.frame)", file: file, line: line)
            // The keyboard element starts under its suggestion strip (about 44 pt): the bar sits on the strip.
            XCTAssertGreaterThan(part.frame.maxY, keyboard.frame.minY - 80,
                                 "\(state): the bar's \(name) \(part.frame) sits on the keyboard \(keyboard.frame)", file: file, line: line)
        }
    }

    /// New Message's message field.
    @MainActor private func composerBar(_ app: XCUIApplication) -> XCUIElement {
        sheetBar(app, .textView, "conversation.composer.text")
    }

    /// A control of the sheet's own bar (`conversation.compose.bar`), never the same-named control of
    /// a conversation shown under To:.
    @MainActor private func sheetBar(_ app: XCUIApplication, _ type: XCUIElement.ElementType, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)["conversation.compose.bar"].descendants(matching: type).matching(identifier: identifier).firstMatch
    }

    @MainActor private func visibleCells(_ list: XCUIElement) -> [CGRect] {
        list.cells.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.map(\.frame)
    }

    /// The app's `-cmux-mobile-kbd-pin-trace` file (its path in the probe's `file=`), attached whole.
    @MainActor private func attachTrace(_ app: XCUIApplication, _ name: String) {
        let probe = app.staticTexts["debug.kbd-pin"]
        guard probe.exists, let value = probe.value as? String,
              let token = value.split(separator: " ").first(where: { $0.hasPrefix("file=") }) else { return }
        let path = token.dropFirst("file=".count).replacingOccurrences(of: "%20", with: " ")
        guard let trace = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let attachment = XCTAttachment(string: trace)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
