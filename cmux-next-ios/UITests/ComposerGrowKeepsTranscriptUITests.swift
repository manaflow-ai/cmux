import XCTest

/// I36 (Aziz, 2026-12-03): "no matter where the viewport is, the bottom of the live viewport must
/// stay pinned to the composer bar and keyboard". A reader scrolled up keeps what sits right above
/// the composer right above it while the composer grows or shrinks: every row moves with the
/// composer's top edge, the top of the transcript is what gets covered. This replaces the rule of
/// cmux#42737 (user report 2026-11-12), under which the rows stood still and the taller composer
/// covered the ones just above it. A reader on the newest turn sees it ride above the composer.
/// Frame by frame: ChatBottomPinUITests.
final class ComposerGrowKeepsTranscriptUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testScrolledUpTranscriptRidesGrowingComposer() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The pin trace's probe gives the composer's top edge as the app lays it out.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat",
                                "-cmux-mobile-kbd-pin-trace"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "chat composer field\n\(app.debugDescription)")
        if !app.keyboards.firstMatch.exists { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        field.typeText("one")

        // Scroll up with a drag that stays above the composer (one that reaches it takes the
        // keyboard down).
        let jump = app.buttons["Jump to bottom"].firstMatch
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(jump.waitForExistence(timeout: 10), "scrolled away from the newest turn")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up")
        attach(app, "scrolled-up-1-line")

        let before = visibleRows(app)
        XCTAssertFalse(before.isEmpty, "rows to watch in the transcript\n\(app.debugDescription)")
        let oneLine = field.frame
        let edge = composerTop(app)

        // Grow three lines, then take them back.
        for _ in 0..<3 { field.typeText("\nanother line") }
        let grown = field.frame
        XCTAssertGreaterThan(grown.height, oneLine.height + 20, "the composer grew")
        attach(app, "scrolled-up-4-lines")
        XCTAssertTrue(jump.exists, "still scrolled up: the growth did not jump to the newest turn")
        assertMoved(before, visibleRows(app), by: composerTop(app) - edge, "after the composer grew three lines")

        for _ in 0..<("\nanother line".count * 3) { field.typeText(XCUIKeyboardKey.delete.rawValue) }
        XCTAssertEqual(field.frame.height, oneLine.height, accuracy: 1, "the composer is one line again")
        attach(app, "scrolled-up-back-to-1-line")
        assertMoved(before, visibleRows(app), by: composerTop(app) - edge, "after the composer shrank back")
    }

    /// The other half: a reader on the newest turn keeps seeing it, riding above the taller composer.
    @MainActor
    func testFollowingTranscriptRidesAboveGrowingComposer() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "chat composer field\n\(app.debugDescription)")
        if !app.keyboards.firstMatch.exists { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        field.typeText("one")
        XCTAssertFalse(app.buttons["Jump to bottom"].firstMatch.exists, "following the newest turn")
        let before = lowestRowBottom(app, above: field.frame.minY)

        for _ in 0..<3 { field.typeText("\nanother line") }
        attach(app, "following-4-lines")
        let top = field.frame.minY
        let after = lowestRowBottom(app, above: top)
        XCTAssertFalse(app.buttons["Jump to bottom"].firstMatch.exists, "still following the newest turn")
        XCTAssertLessThan(after, before - 20, "the newest turn rose with the composer (\(before) -> \(after))")
        XCTAssertGreaterThan(after, top - 120, "the newest turn sits right above the composer (row \(after), composer \(top))")
    }

    /// The composer's top edge on screen once it holds still: the pin trace's `ct`, the edge the
    /// transcript's bottom inset follows. The field's own frame is not it: the composer's padding
    /// around a multi-line field differs from a one-line one.
    @MainActor
    private func composerTop(_ app: XCUIApplication) -> CGFloat {
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "the pin trace's probe")
        let read = { () -> CGFloat? in
            (probe.value as? String ?? "").split(separator: " ").first { $0.hasPrefix("ct=") }
                .flatMap { Double($0.dropFirst(3)) }.map { CGFloat($0) }
        }
        var last = read()
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            let now = read()
            if let now, now == last { return now }
            last = now
        }
        XCTFail("the composer's edge did not hold still: \(probe.value as? String ?? "-")")
        return last ?? 0
    }

    /// The bottom of the lowest transcript row drawn above `limit` (screen y): its text, or the row's
    /// cell when it ends in something other than text (the demo's question card ends in its Back
    /// and Answer buttons: on an iPhone 17 Pro Max its last text sat 132 pt above the composer).
    @MainActor
    private func lowestRowBottom(_ app: XCUIApplication, above limit: CGFloat) -> CGFloat {
        let list = app.collectionViews.firstMatch
        let frames = list.staticTexts.allElementsBoundByIndex.map(\.frame) + list.cells.allElementsBoundByIndex.map(\.frame)
        return frames.filter { $0.height > 0 && $0.maxY <= limit + 1 }.map(\.maxY).max() ?? 0
    }

    /// Transcript text elements on screen between the header and the composer, by label: their
    /// screen y. Rows near the composer are the ones that must ride it.
    @MainActor
    private func visibleRows(_ app: XCUIApplication) -> [String: CGFloat] {
        let height = app.windows.firstMatch.frame.height
        var rows: [String: CGFloat] = [:]
        let texts = app.collectionViews.firstMatch.staticTexts.allElementsBoundByIndex
        for text in texts.prefix(80) {
            let frame = text.frame
            let label = text.label
            guard !label.isEmpty, frame.height > 0, frame.minY > height * 0.2, frame.maxY < height * 0.45 else { continue }
            rows[label] = frame.minY
        }
        return rows
    }

    /// Every watched row still on screen moved by `shift` (the composer's top edge's move).
    @MainActor
    private func assertMoved(_ before: [String: CGFloat], _ after: [String: CGFloat], by shift: CGFloat, _ when: String) {
        var compared = 0
        for (label, y) in before {
            guard let now = after[label] else { continue }
            compared += 1
            XCTAssertEqual(now - y, shift, accuracy: 1, "\(when): \"\(label.prefix(40))\" moved \(now - y) pt, the composer \(shift) pt")
        }
        XCTAssertGreaterThan(compared, 0, "\(when): the watched rows are still on screen (before \(before), after \(after))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
