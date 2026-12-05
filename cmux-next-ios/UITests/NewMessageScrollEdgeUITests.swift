import XCTest

/// New Message's list scrolls under the title, To: and the message bar into UIKit's own scroll
/// edge effect (Aziz, 2026-12-04: "activate the top and bottom scroll edge effect via native apis",
/// checked with a list of more than 20 Chiefs). The demo Home `new-message-many` has the Mac's Chief,
/// Builder, Reviewer, a second Builder and 26 more Chiefs. Real touches, light then dark: the list at
/// rest, mid-scroll (rows under both bars), at the end and back at rest; typed matches (no message
/// bar: the rows run to the keyboard); the refusal line under To:; a Chief's conversation under To:.
final class NewMessageScrollEdgeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testManyChiefsScrollUnderToAndTheMessageBar() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                    "-cmux-mobile-demo", "new-message-many"]
            app.launch()
            app.passFirstRunSetup(appearTimeout: 6)

            let compose = app.buttons["home.compose"].firstMatch
            XCTAssertTrue(compose.waitForExistence(timeout: 30), "\(look): compose button\n\(app.debugDescription)")
            _ = app.buttons["home.row.conv-chief-26"].waitForExistence(timeout: 10)
            compose.tap()
            let list = app.tables["conversation.compose.suggestions"]
            let to = app.textFields["conversation.compose.to"]
            let plus = app.buttons["conversation.composer.plus"]
            guard list.waitForExistence(timeout: 10), to.waitForExistence(timeout: 5), plus.waitForExistence(timeout: 5) else {
                XCTFail("\(look): New Message's list, To: and message bar\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            pause(1)
            let chiefs = list.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.compose.suggestion.chief'"))
            XCTAssertGreaterThan(chiefs.count, 20, "\(look): more than 20 Chiefs listed")
            // The list itself runs under To: and the bar; at rest its rows sit between them.
            XCTAssertLessThan(list.frame.minY, to.frame.minY, "\(look): the list runs under To:")
            XCTAssertGreaterThan(list.frame.maxY, plus.frame.maxY, "\(look): the list runs under the message bar")
            let header = list.cells["conversation.compose.section.Chiefs"]
            XCTAssertTrue(header.exists && header.frame.minY >= to.frame.maxY, "\(look): at rest the rows start under To:")
            let restY = header.frame.minY
            attach(app, "\(look)-1-rest")

            // Mid-scroll: rows pass under To: (and the title) and under the bar.
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach(app, "\(look)-2-scrolled")
            let cells = visibleCells(list)
            XCTAssertTrue(cells.contains { $0.minY < to.frame.maxY && $0.maxY > list.frame.minY }, "\(look): a row under To:")
            XCTAssertTrue(cells.contains { $0.maxY > plus.frame.minY && $0.minY < list.frame.maxY }, "\(look): a row under the message bar")

            // The end: the last Chief rests above the bar.
            for _ in 0..<4 { list.swipeUp(velocity: .fast) }
            pause(1.5)
            attach(app, "\(look)-3-end")
            let last = app.cells["conversation.compose.suggestion.chief:mac:conv-builder-2"]
            if last.exists { XCTAssertLessThanOrEqual(last.frame.maxY, plus.frame.minY + 2, "\(look): the last row rests above the bar") }

            // Back to the top, one swipe at a time: a swipe down on a list already at its top would
            // pull the sheet down and close it.
            scrollToTop(list, header: header, restY: restY)
            XCTAssertTrue(list.exists, "\(look): New Message is still up")
            XCTAssertEqual(header.frame.minY, restY, accuracy: 1, "\(look): back at rest under To:")
            attach(app, "\(look)-4-back-at-rest")

            // Typed matches: the message bar hides and the rows run to the keyboard.
            to.typeText("Chief")
            pause(1.2)
            XCTAssertFalse(plus.exists && plus.isHittable, "\(look): matches hide the message bar")
            attach(app, "\(look)-5-typed")
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach(app, "\(look)-6-typed-scrolled")
            to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
            pause(1)
            scrollToTop(list, header: header, restY: restY)

            // The refusal line: a message with nobody in To: says so under To:, and the rows start under it.
            let field = app.textViews["conversation.composer.text"]
            if field.waitForExistence(timeout: 5) {
                field.tap()
                field.typeText("hi")
                app.buttons["conversation.composer.send"].tap()
                let notice = app.staticTexts["conversation.compose.notice"]
                XCTAssertTrue(notice.waitForExistence(timeout: 5), "\(look): the refusal line under To:")
                pause(1)
                if header.exists, notice.exists { XCTAssertGreaterThanOrEqual(header.frame.minY, notice.frame.maxY, "\(look): rows start under the refusal line") }
                let noticeRestY = header.exists ? header.frame.minY : restY
                attach(app, "\(look)-7-refusal")
                list.swipeUp(velocity: .slow)
                pause(1.2)
                attach(app, "\(look)-8-refusal-scrolled")
                scrollToTop(list, header: header, restY: noticeRestY)
            } else {
                XCTFail("\(look): the message field\n\(app.debugDescription)")
            }

            // A Chief picked: its conversation under To:, whose transcript takes the top edge. The first
            // Chief on screen (the Mac's own Chief can sit below the 26 others, off screen).
            let chief = chiefs.allElementsBoundByIndex.first { $0.exists && $0.isHittable }
            XCTAssertNotNil(chief, "\(look): a Chief to pick")
            if let chief {
                chief.tap()
                XCTAssertTrue(app.otherElements["conversation.compose.existing"].waitForExistence(timeout: 10)
                              || app.descendants(matching: .any)["conversation.compose.existing"].waitForExistence(timeout: 5),
                              "\(look): the Chief's conversation under To:")
                pause(1.5)
                attach(app, "\(look)-9-existing-conversation")
            }
            app.terminate()
        }
    }

    /// Drags the rows down until the first one is back at `restY` (where it rested before any
    /// scroll). Each drag goes 40 pt past what is left, so it never ends inside the touch's slop
    /// (a smaller drag does not scroll at all), and holds before lifting, so nothing flings: the
    /// little left over pulls the sheet a few points, and a held sheet springs back.
    @MainActor private func scrollToTop(_ list: XCUIElement, header: XCUIElement, restY: CGFloat) {
        for _ in 0..<12 {
            let left = header.exists ? restY - header.frame.minY : 300
            if left <= 0.5 { return }
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: min(300, left + 40))),
                        withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(0.8)
        }
    }

    @MainActor private func visibleCells(_ list: XCUIElement) -> [CGRect] {
        list.cells.allElementsBoundByIndex.filter(\.exists).map(\.frame)
    }

    private func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
