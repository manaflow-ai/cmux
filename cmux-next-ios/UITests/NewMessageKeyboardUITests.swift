import XCTest

/// New Message's message bar rides the keyboard (Aziz, 2026-12-10: "in New MEssage the kaybord
/// overtakes the composer"). With To: focused and a name typed, the bar went away while the matches
/// showed, so the keyboard seemed to cover it. The bar now stays on the keyboard's top edge in every
/// state: To: focused, a name typed in To: (its matches scroll above the bar), the bar's own field
/// focused, and with the keyboard down. Real touches and typing, light then dark, on the demo
/// `new-message-many` (New Message from the Chief tab's "…" menu, more than 20 Chiefs).
final class NewMessageKeyboardUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testTheMessageBarSitsAboveTheKeyboard() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                    "-cmux-mobile-demo", "new-message-many"]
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
            // The matches end above the bar at rest and scroll under it.
            let bar = composerBar(app)
            if bar.exists, let last = visibleCells(list).max(by: { $0.maxY < $1.maxY }) {
                XCTAssertLessThanOrEqual(last.minY, bar.frame.minY, "\(look): a match shows above the bar")
            }
            let firstMatch = chiefs.element(boundBy: 0)
            let before = firstMatch.exists ? firstMatch.frame.minY : 0
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach("\(look)-3-to-typed-scrolled")
            XCTAssertTrue(!firstMatch.exists || firstMatch.frame.minY < before - 20, "\(look): the matches scroll")
            assertBarAboveKeyboard(app, keyboard, "\(look), matches scrolled")

            // The bar's own field focused: To: keeps its text, the bar stays on the keyboard.
            let field = app.inNewMessage(.textView, "conversation.composer.text")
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
            let plus = app.inNewMessage(.button, "conversation.composer.plus")
            if plus.waitForExistence(timeout: 3), plus.isHittable {
                plus.tap()
                let photos = app.descendants(matching: .any)["conversation.apps.photo.on.rectangle"]
                if photos.waitForExistence(timeout: 5) {
                    photos.tap()
                    pause(2.5)
                    attach("\(look)-5-picker-keyboard-down")
                    let cancel = app.buttons["Cancel"].firstMatch
                    if cancel.waitForExistence(timeout: 5) { cancel.tap() } else { app.swipeDown(velocity: .fast) }
                    pause(1.5)
                    attach("\(look)-6-back-from-picker")
                    if keyboard.exists, keyboard.frame.height > 0 {
                        assertBarAboveKeyboard(app, keyboard, "\(look), back from the picker")
                    } else {
                        let bar = composerBar(app)
                        XCTAssertTrue(bar.exists && bar.isHittable, "\(look): the bar shows with the keyboard down")
                        XCTAssertLessThanOrEqual(bar.frame.maxY, app.frame.maxY, "\(look): the bar is on screen")
                    }
                }
            }
            app.terminate()
        }
    }

    /// The message bar (its field, + and the record or send button) lies wholly above the keyboard.
    @MainActor private func assertBarAboveKeyboard(_ app: XCUIApplication, _ keyboard: XCUIElement, _ state: String,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        let bar = composerBar(app)
        guard bar.exists, keyboard.exists else {
            XCTFail("\(state): the message bar (\(bar.exists)) and the keyboard (\(keyboard.exists)) are on screen", file: file, line: line)
            return
        }
        XCTAssertTrue(bar.isHittable, "\(state): the message bar takes touches", file: file, line: line)
        XCTAssertGreaterThan(bar.frame.height, 20, "\(state): the message bar has its height", file: file, line: line)
        XCTAssertLessThanOrEqual(bar.frame.maxY, keyboard.frame.minY + 0.5,
                                 "\(state): the message bar \(bar.frame) ends above the keyboard \(keyboard.frame)", file: file, line: line)
        XCTAssertGreaterThan(bar.frame.maxY, keyboard.frame.minY - 40,
                             "\(state): the message bar \(bar.frame) sits on the keyboard \(keyboard.frame)", file: file, line: line)
    }

    /// New Message's message field: the bar's frame.
    @MainActor private func composerBar(_ app: XCUIApplication) -> XCUIElement {
        app.inNewMessage(.textView, "conversation.composer.text")
    }

    @MainActor private func visibleCells(_ list: XCUIElement) -> [CGRect] {
        list.cells.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.map(\.frame)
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
