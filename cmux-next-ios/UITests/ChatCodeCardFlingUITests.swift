import XCTest

/// A vertical fling that starts on a capped code card ("Show all 80 lines") moves the transcript, both
/// ways. The card's code is taller than its window; while its scroll area was as tall as the code, a
/// fling on it scrolled the code (toward newer rows always; toward older rows it rubber-banded at the
/// code's top on an iPhone 17 Pro) and the transcript stayed where it was: the chat engines bench's
/// loadOlder flings stopped on such a card for good (2026-12-04).
final class ChatCodeCardFlingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the transcript comes to rest")], timeout: seconds)
    }

    /// The list's offset (the rig's `list.scroll.probe`).
    @MainActor
    private func offset(_ app: XCUIApplication) -> CGFloat? {
        let probe = app.descendants(matching: .any)["list.scroll.probe"].firstMatch
        guard probe.exists else { return nil }
        for part in probe.label.split(separator: " ") {
            let pair = part.split(separator: "=")
            if pair.count == 2, pair[0] == "y", let value = Double(pair[1]) { return CGFloat(value) }
        }
        return nil
    }

    /// A point on the capped card's code: under its Copy code button (the card's header), which stays
    /// on screen when the card's lower half (and its Show all button) has moved under the composer.
    @MainActor
    private func onTheCode(_ app: XCUIApplication, showAll: XCUIElement) throws -> CGPoint {
        let copies = app.buttons.matching(NSPredicate(format: "label == %@", "Copy code")).allElementsBoundByIndex
        let header = try XCTUnwrap(copies.map(\.frame).filter { $0.maxY < showAll.frame.minY }.max { $0.minY < $1.minY },
                                   "the capped card's Copy code button\n\(app.debugDescription)")
        return CGPoint(x: app.windows.firstMatch.frame.midX, y: header.maxY + 70)
    }

    /// A fling from `y` (window points) on the code, `dy` points down (toward older rows) or up.
    @MainActor
    private func fling(_ app: XCUIApplication, x: CGFloat, y: CGFloat, dy: CGFloat) {
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: x, dy: y))
        start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)), withVelocity: .fast, thenHoldForDuration: 0)
    }

    @MainActor
    func testAFlingOnACappedCodeCardMovesTheTranscript() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "chat"
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "6"
        app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_SETTLE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_LONG_CODE"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_LARGE_DIFF"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_LEAVE_NEWEST"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCROLL_PROBE"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"]
        app.launch()
        defer { app.terminate() }

        // The newest answer's 80-line code block: a card capped with Show all.
        let showAll = app.buttons["Show all 80 lines"].firstMatch
        XCTAssertTrue(showAll.waitForExistence(timeout: 60), "the chat opens on the capped code card\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["list.scroll.probe"].waitForExistence(timeout: 20), "the rig's scroll probe shows")
        pause(2)
        attach(app, "code-card-1-open")

        let window = app.windows.firstMatch.frame
        var notes: [String] = []
        defer {
            let note = XCTAttachment(string: notes.joined(separator: "\n"))
            note.name = "code-card-fling"
            note.lifetime = .keepAlways
            add(note)
        }

        // 1. Off the card (the answer's last line, under the card), a slow drag toward older rows with
        // no coast: the card moves down the screen, the transcript now has room toward newer rows.
        let below = CGPoint(x: showAll.frame.midX, y: showAll.frame.maxY + 50)
        XCTAssertTrue(window.contains(below), "the line under the card is on screen at \(below)")
        let start = try XCTUnwrap(offset(app), "the scroll probe reads the offset")
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: below.x, dy: below.y))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 220)), withVelocity: .slow, thenHoldForDuration: 0.4)
        pause(1.5)
        let away = try XCTUnwrap(offset(app))
        notes.append("off the card, a drag toward older rows: offset \(start) -> \(away)")
        XCTAssertGreaterThan(start - away, 120, "a drag off the card moves the transcript (offset \(start) -> \(away))")

        // 2. On the code, a fling toward newer rows. The card's own scroll area has code below what it
        // shows, so while it scrolled vertically it took this fling and the transcript stayed.
        var point = try onTheCode(app, showAll: showAll)
        var x = point.x
        var y = point.y
        XCTAssertTrue(y < window.maxY - 220, "the code is on screen above the composer at \(x), \(y)")
        attach(app, "code-card-2-moved-away")
        fling(app, x: x, y: y, dy: -320)
        pause(2.5)
        attach(app, "code-card-3-flung-newer")
        let newer = try XCTUnwrap(offset(app))
        notes.append("on the code at \(x), \(y), a fling toward newer rows: offset \(away) -> \(newer)")
        XCTAssertGreaterThan(newer - away, 100,
                             "a fling that starts on a capped code card moves the transcript toward newer rows (offset \(away) -> \(newer))")

        // 3. On the code again, a fling toward older rows.
        point = try onTheCode(app, showAll: showAll)
        x = point.x
        y = point.y
        XCTAssertTrue(y > window.minY + 120 && y < window.maxY - 220, "the code is on screen at \(x), \(y)")
        let before = try XCTUnwrap(offset(app))
        fling(app, x: x, y: y, dy: 320)
        pause(2.5)
        attach(app, "code-card-4-flung-older")
        let older = try XCTUnwrap(offset(app))
        notes.append("on the code at \(x), \(y), a fling toward older rows: offset \(before) -> \(older)")
        XCTAssertGreaterThan(before - older, 200,
                             "a fling that starts on a capped code card moves the transcript toward older rows (offset \(before) -> \(older))")
        XCTAssertEqual(app.state, .runningForeground, "no crash")
    }
}
