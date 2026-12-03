import XCTest

/// Reply on a Feed row opens its reply field (the capsule) under the row and raises the keyboard.
/// The field must end up whole above the keyboard, about 12 pt clear of it. The list moves only
/// when the keyboard would cover the field, and then only as far as it must; closing the reply
/// moves nothing but a list left past its end, which comes back to its end.
///
/// Before the fix (Aziz's recording, 2026-11-28, four taps of four), Reply first scrolled the row
/// to the list's bottom edge as it was without a keyboard (`scrollToRow(at:at: .bottom)`), then
/// raised the keyboard, which covered the field (689-729 pt against a keyboard top of 585 pt), and
/// nothing scrolled after it. Each case attaches its frames and screenshots.
///
/// Each case also holds for 3 s after the keyboard settles and walks the whole accessibility tree once
/// (as VoiceOver does), then checks that the field and its row have not moved. Before the list's
/// estimate fix, a toggle left the rows above the screen at a flat 140 pt guess, and that walk grew
/// them back about 2.5 s later, moving the list by up to hundreds of points.
final class FeedReplyKeyboardUITests: XCTestCase {
    /// The clear room the field keeps above the keyboard (`FeedReplyReveal.gap`).
    private let gap: CGFloat = 12
    /// How far a field that had to move may land above `gap` (the keyboard's frame as XCTest reads
    /// it and as the app's notification gives it can differ by a few points).
    private let slack: CGFloat = 8

    override func setUp() {
        continueAfterFailure = false
    }

    /// The list's top, its first row: the field opens where the footer was. When the keyboard leaves
    /// it clear, the list does not move (its header stays put); when it would cover it, the list
    /// moves only far enough. Sending closes the reply with nothing moving.
    @MainActor
    func testFirstRowAtTheTop() {
        let (app, list) = launch()
        let chip = app.buttons["All"].firstMatch
        settleRows(list)
        let area = visibleArea(app)
        guard let row = rows(list).first(where: { $0.reply.map { area.contains($0) } ?? false }), let reply = row.reply else {
            return XCTFail("no row with Reply at the top\n\(app.debugDescription)")
        }
        let header = chip.frame.minY
        attach(app, "top-before")

        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        let (field, keyboard) = openField(app, list, row.id)
        attach(app, "top-open")
        note("top-open", ["row": row.frame, "reply": reply, "field": field, "keyboard": keyboard, "list": list.frame],
             extra: "header before \(header) after \(chip.frame.minY)\n\(list.value as? String ?? "")")
        assertAboveKeyboard(field, keyboard, area: area, "top")
        // The field opens 6 pt under the footer's old top, 40 pt tall: clear of the keyboard, the list stays.
        if reply.minY + 46 + gap <= keyboard.minY {
            XCTAssertEqual(chip.frame.minY, header, accuracy: 1, "Reply moved the list although the field showed above the keyboard")
        } else {
            XCTAssertGreaterThanOrEqual(field.maxY, keyboard.minY - gap - slack, "the list moved further than the field needed")
        }

        assertHoldsStill(app, list, row.id, field: field, "top")

        let opened = chip.frame.minY
        send(app, list, row.id)
        attach(app, "top-closed")
        XCTAssertEqual(chip.frame.minY, opened, accuracy: 1, "closing the reply moved the list")
    }

    /// Mid-list, a row whose footer sits in the upper half (another row above it on screen): the
    /// field shows above the keyboard and the list keeps its offset, before and after the reply closes.
    /// The case of Aziz's taps: before the fix the row went down to the list's bottom, under the keyboard.
    @MainActor
    func testRowInTheUpperHalfKeepsTheListStill() {
        let (app, list) = launch()
        for _ in 0..<3 { drag(app, list, by: 340) }
        let area = visibleArea(app)
        let half = app.frame.height * 0.5
        guard let found = place(app, list, area: area, where: { $0.minY + 46 < half }) else {
            return XCTFail("no row with its Reply in the upper half\n\(app.debugDescription)")
        }
        let (anchor, row) = found
        let anchorTop = list.cells[anchor.id].frame.minY
        let rowTop = list.cells[row.id].frame.minY
        attach(app, "upper-before")

        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        let (field, keyboard) = openField(app, list, row.id)
        attach(app, "upper-open")
        note("upper-open", ["anchor": anchor.frame, "row": row.frame, "field": field, "keyboard": keyboard, "list": list.frame],
             extra: "anchor top \(anchorTop) -> \(list.cells[anchor.id].frame.minY); row top \(rowTop) -> \(list.cells[row.id].frame.minY)\n\(list.value as? String ?? "")")
        assertAboveKeyboard(field, keyboard, area: area, "upper half")
        XCTAssertEqual(list.cells[anchor.id].frame.minY, anchorTop, accuracy: 1, "Reply moved the list although the field showed above the keyboard")
        XCTAssertEqual(list.cells[row.id].frame.minY, rowTop, accuracy: 1, "Reply moved the row")
        assertHoldsStill(app, list, row.id, field: field, "upper half")

        send(app, list, row.id)
        attach(app, "upper-closed")
        XCTAssertEqual(list.cells[anchor.id].frame.minY, anchorTop, accuracy: 1, "closing the reply moved the list")
    }

    /// The first row on screen with its top under the bar (its first lines scrolled away) and its Reply
    /// in the upper half: the field opens under the row's text and the row keeps its top, so the text
    /// being read stays where it is. Before, the list kept the row below in place and the row grew
    /// upward: the list moved up by the field's height (its trace's `restore`), and the text jumped up
    /// until the table's update ended and put the old offset back. The settled frames match either way,
    /// so the case also reads the list's DEBUG trace: the tap must move nothing. Then two new lines in
    /// the reply, with the field already clear of the keyboard, move nothing either (kept from the row
    /// below, the row's text went up a line with each line).
    @MainActor
    func testRowUnderTheBarKeepsItsText() {
        let (app, list) = launch()
        guard let opened = openUnderBar(app, list, "under") else { return }
        let (row, rowTop, field, area) = opened
        assertHoldsStill(app, list, row.id, field: field, "under the bar")

        let traced = Set(trace(list))
        list.cells[row.id].textViews.firstMatch.typeText("one\ntwo\nthree")
        let (grown, keyboard) = settledField(app, list, row.id)
        attach(app, "under-three-lines")
        note("under-three-lines", ["field": grown, "keyboard": keyboard, "row": list.cells[row.id].frame],
             extra: "row top \(rowTop) -> \(list.cells[row.id].frame.minY)\n\(list.value as? String ?? "")")
        let moves = trace(list).filter { !traced.contains($0) && ($0.contains(" restore ") || $0.contains(" reply ")) }
        XCTAssertTrue(moves.isEmpty, "a new line moved the list though its field showed, the row's text going up a line each: \(moves)")
        XCTAssertGreaterThan(grown.height, field.height + 30, "the draft did not grow the field")
        XCTAssertEqual(list.cells[row.id].frame.minY, rowTop, accuracy: 1,
                       "a new line moved the text of a row whose top is under the bar by \(list.cells[row.id].frame.minY - rowTop) pt")
        assertAboveKeyboard(grown, keyboard, area: area, "under the bar, three lines")
        assertHoldsStill(app, list, row.id, field: grown, "under_the_bar_three_lines")
    }

    /// The same row, its reply closed with Reply again (cancelled): the field goes from under the row's
    /// text and the row keeps its top, so that text stays where it was read. Kept from the row below (as a
    /// shrinking Show less row is), the text went down by the field's height.
    @MainActor
    func testRowUnderTheBarKeepsItsTextWhenCancelled() {
        let (app, list) = launch()
        guard let opened = openUnderBar(app, list, "cancel") else { return }
        let (row, rowTop, _, _) = opened
        let traced = Set(trace(list))
        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard stayed up after the reply closed")
        assertClosedInPlace(app, list, row.id, rowTop: rowTop, since: traced, "cancel")
    }

    /// The same row, its reply sent: the field closes (the mock Feed's send fails and says so under the
    /// row) and the row keeps its top, as when cancelled.
    @MainActor
    func testRowUnderTheBarKeepsItsTextWhenSent() {
        let (app, list) = launch()
        guard let opened = openUnderBar(app, list, "sent") else { return }
        let (row, rowTop, _, _) = opened
        list.cells[row.id].textViews.firstMatch.typeText("ok")
        let traced = Set(trace(list))
        let send = list.cells[row.id].buttons["Send reply"].firstMatch
        XCTAssertTrue(send.isHittable, "Send is not on screen\n\(app.debugDescription)")
        send.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard stayed up after the reply closed")
        assertClosedInPlace(app, list, row.id, rowTop: rowTop, since: traced, "sent")
    }

    /// The same row, its reply sent to a chat that refuses it a moment later (as a Mac's refusal arrives):
    /// the field closes, then the refusal's line grows the row under its replies. The row keeps its top
    /// through both, so its text stays where it was read. Kept from the row below, the late line moved
    /// that text up by the line's height.
    @MainActor
    func testRowUnderTheBarKeepsItsTextWhenRefusedLater() {
        // The refusal comes when the test signals it, once the field has closed and the closed row is read
        // (`FeedScreenRig.replyRefusal`). A timer from the send raced the close: on a slow simulator the line
        // had come before the row was read, and the row had nothing left to grow (654cd906).
        let (app, list) = launch(env: ["CMUX_MOBILE_FEED_REPLY_REFUSAL": "signal"])
        guard let opened = openUnderBar(app, list, "refused") else { return }
        let (row, rowTop, _, _) = opened
        list.cells[row.id].textViews.firstMatch.typeText("ok")
        let send = list.cells[row.id].buttons["Send reply"].firstMatch
        XCTAssertTrue(send.isHittable, "Send is not on screen\n\(app.debugDescription)")
        send.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard stayed up after the reply closed")
        settle { [list.cells[row.id].frame] }
        attach(app, "refused-sent")
        let sentHeight = list.cells[row.id].frame.height
        let traced = Set(trace(list))
        RigSignal.post("feed-reply-refuse")
        // The refusal's line grows the row. Read from the row's frame and the list's trace: the cell's own
        // accessibility children were still the open field's after it closed (the app's UI hierarchy).
        let grows = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in list.cells[row.id].frame.height > sentHeight + 10 }, object: nil)
        let grown = XCTWaiter().wait(for: [grows], timeout: 10) == .completed
        XCTAssertTrue(grown, "the refusal's line never grew the row (\(sentHeight) pt)\n\(list.value as? String ?? "")")
        settle { [list.cells[row.id].frame, list.frame] }
        attach(app, "refused-later")
        note("refused-later", ["row": list.cells[row.id].frame, "list": list.frame],
             extra: "row top \(rowTop) -> \(list.cells[row.id].frame.minY), height \(sentHeight) -> \(list.cells[row.id].frame.height)\n\(list.value as? String ?? "")")
        let moves = trace(list).filter { !traced.contains($0) && $0.contains(" restore ") }
        XCTAssertTrue(moves.isEmpty, "the late refusal moved the list, the row's text going up by the line's height: \(moves)")
        XCTAssertEqual(list.cells[row.id].frame.minY, rowTop, accuracy: 1,
                       "the late refusal moved the text of a row whose top is under the bar by \(list.cells[row.id].frame.minY - rowTop) pt")
    }

    /// Mid-list, a row low on the screen, its footer where the keyboard will be: the list moves just
    /// far enough for the field to show `gap` above the keyboard. Each new line of the draft keeps it there.
    @MainActor
    func testLowRowMovesOnlyAsFarAsNeeded() {
        let (app, list) = launch()
        for _ in 0..<2 { drag(app, list, by: 340) }
        let area = visibleArea(app)
        let low = app.frame.height * 0.72
        guard let row = place(app, list, area: area, where: { $0.minY + 46 > low })?.row else {
            return XCTFail("no row with its Reply low on the screen\n\(app.debugDescription)")
        }
        attach(app, "low-before")

        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        var (field, keyboard) = openField(app, list, row.id)
        attach(app, "low-open")
        note("low-open", ["row": row.frame, "reply": row.reply ?? .zero, "field": field, "keyboard": keyboard, "list": list.frame],
             extra: list.value as? String ?? "")
        assertAboveKeyboard(field, keyboard, area: area, "low")
        XCTAssertGreaterThanOrEqual(field.maxY, keyboard.minY - gap - slack, "the list moved further than the field needed")
        assertHoldsStill(app, list, row.id, field: field, "low")

        // A draft that grows by a line at a time, one line per call (XCUITest lets the app go idle between
        // calls, as between a person's lines): every frame committed or shown has the field whole above the
        // keyboard (``assertShownClear``). The fast and pasted cases below send the lines without the pauses.
        let text = list.cells[row.id].textViews.firstMatch
        let traced = Set(trace(list))
        for line in ["one", "\ntwo", "\nthree", "\nfour"] { text.typeText(line) }
        (field, keyboard) = settledField(app, list, row.id)
        XCTAssertFalse(trace(list).filter { !traced.contains($0) && $0.contains(" reply ") }.isEmpty, "the growing field never moved the list")
        assertShownClear(list, row.id, since: traced, "four lines")
        attach(app, "low-four-lines")
        note("low-four-lines", ["field": field, "keyboard": keyboard], extra: list.value as? String ?? "")
        XCTAssertGreaterThan(field.height, 80, "the draft did not grow the field")
        assertAboveKeyboard(field, keyboard, area: area, "four lines")
        XCTAssertGreaterThanOrEqual(field.maxY, keyboard.minY - gap - slack, "the field grew away from the keyboard")
        assertHoldsStill(app, list, row.id, field: field, "four lines")
    }

    /// The same low row, the four lines typed in one call as fast as XCUITest types (each line's table
    /// update can still be in flight when the next line comes, as with fast typing on a busy phone or a
    /// held Return): every frame committed or shown has the field whole above the keyboard and the row's
    /// text never going down (``assertShownClear``).
    @MainActor
    func testLowRowFastLinesStayAboveTheKeyboard() {
        let (app, list) = launch()
        guard let row = openLow(app, list, "fast") else { return }
        let traced = Set(trace(list))
        list.cells[row.id].textViews.firstMatch.typeText("one\ntwo\nthree\nfour")
        let (field, keyboard) = settledField(app, list, row.id)
        attach(app, "fast-four-lines")
        note("fast-four-lines", ["field": field, "keyboard": keyboard], extra: list.value as? String ?? "")
        XCTAssertGreaterThan(field.height, 80, "the draft did not grow the field")
        assertAboveKeyboard(field, keyboard, area: visibleArea(app), "fast lines")
        assertShownClear(list, row.id, since: traced, "fast lines")
    }

    /// The same low row, a four-line draft pasted through the edit menu (the simulator's keyboard drops
    /// Command-V): the field grows three lines at once, and every frame committed or shown has it whole
    /// above the keyboard (``assertShownClear``).
    @MainActor
    func testLowRowPastedDraftStaysAboveTheKeyboard() {
        let (app, list) = launch()
        guard let row = openLow(app, list, "paste") else { return }
        let text = list.cells[row.id].textViews.firstMatch
        UIPasteboard.general.string = "one\ntwo\nthree\nfour"
        let traced = Set(trace(list))
        text.tap()
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the edit menu offers Paste\n\(app.debugDescription)")
        paste.tap()
        let (field, keyboard) = settledField(app, list, row.id)
        attach(app, "paste-four-lines")
        note("paste-four-lines", ["field": field, "keyboard": keyboard], extra: list.value as? String ?? "")
        XCTAssertEqual(text.value as? String, "one\ntwo\nthree\nfour", "the paste did not land in the field")
        XCTAssertGreaterThan(field.height, 80, "the pasted draft did not grow the field")
        assertAboveKeyboard(field, keyboard, area: visibleArea(app), "pasted draft")
        assertShownClear(list, row.id, since: traced, "pasted draft")
    }

    /// The last row at the list's very end, a four-line draft pasted (the field grows three lines at once,
    /// more than the row's footer below it): the list moves past its old end with the row's new height, so
    /// every frame committed or shown has the field whole above the keyboard (``assertShownClear``).
    @MainActor
    func testLastRowPastedDraftStaysAboveTheKeyboard() {
        let (app, list) = launch()
        guard let last = scrollToEnd(app, list) else {
            return XCTFail("could not reach the list's end\n\(app.debugDescription)")
        }
        guard let reply = last.reply, visibleArea(app).contains(reply) else {
            return XCTFail("the last row's Reply is not on screen (\(last.frame))\n\(app.debugDescription)")
        }
        list.cells[last.id].buttons["Reply"].firstMatch.tap()
        _ = openField(app, list, last.id)
        attach(app, "end-paste-open")
        let text = list.cells[last.id].textViews.firstMatch
        UIPasteboard.general.string = "one\ntwo\nthree\nfour"
        let traced = Set(trace(list))
        text.tap()
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "the edit menu offers Paste\n\(app.debugDescription)")
        paste.tap()
        let (field, keyboard) = settledField(app, list, last.id)
        attach(app, "end-paste-four-lines")
        note("end-paste-four-lines", ["field": field, "keyboard": keyboard], extra: list.value as? String ?? "")
        XCTAssertEqual(text.value as? String, "one\ntwo\nthree\nfour", "the paste did not land in the field")
        XCTAssertGreaterThan(field.height, 80, "the pasted draft did not grow the field")
        assertAboveKeyboard(field, keyboard, area: visibleArea(app), "pasted draft at the end")
        assertShownClear(list, last.id, since: traced, "pasted draft at the end")
    }

    /// The last row at the list's very end: the list scrolls past its old end (it takes the
    /// keyboard's room as its bottom inset) to show the field, and when the reply closes it comes
    /// back to its end, with the last row where it rested before.
    @MainActor
    func testLastRowAtTheEnd() {
        let (app, list) = launch()
        guard let last = scrollToEnd(app, list) else {
            return XCTFail("could not reach the list's end\n\(app.debugDescription)")
        }
        let area = visibleArea(app)
        guard let reply = last.reply, area.contains(reply) else {
            return XCTFail("the last row's Reply is not on screen (\(last.frame))\n\(app.debugDescription)")
        }
        let restBottom = list.cells[last.id].frame.maxY
        attach(app, "end-before")

        list.cells[last.id].buttons["Reply"].firstMatch.tap()
        let (field, keyboard) = openField(app, list, last.id)
        attach(app, "end-open")
        note("end-open", ["row": last.frame, "reply": reply, "field": field, "keyboard": keyboard, "list": list.frame],
             extra: "rest bottom \(restBottom)\n\(list.value as? String ?? "")")
        assertAboveKeyboard(field, keyboard, area: area, "end")
        XCTAssertGreaterThanOrEqual(field.maxY, keyboard.minY - gap - slack, "the list moved further than the field needed")
        assertHoldsStill(app, list, last.id, field: field, "end")

        send(app, list, last.id)
        attach(app, "end-closed")
        let bottom = list.cells[last.id].frame.maxY
        note("end-closed", ["row": list.cells[last.id].frame, "list": list.frame], extra: "rest bottom \(restBottom) now \(bottom)\n\(list.value as? String ?? "")")
        XCTAssertEqual(bottom, restBottom, accuracy: 2, "after the reply closed the list did not come back to its end")
    }

    // MARK: Steps

    @MainActor private func launch(env: [String: String] = [:]) -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (name, value) in env { app.launchEnvironment[name] = value }
        // A fixed Feed with long bodies and no live traffic: only the test moves anything.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "24"
        // What each turn commits of an open reply, and each display frame, goes to the list's trace (`shown`).
        app.launchEnvironment["CMUX_MOBILE_FEED_SHOWN_FRAMES"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()
        _ = feedChipsAfterSetup(app)
        // The Finished filter: plain events in time order (no pinned asks), each with Reply.
        app.buttons["Finished"].firstMatch.tap()
        let list = app.collectionViews["feed.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the Feed's table\n\(app.debugDescription)")
        return (app, list)
    }

    /// The keyboard is up and the field and keyboard have stopped moving: their frames. The keyboard is
    /// the on-screen one, keys and all: a simulator with a hardware keyboard shows none, and proves nothing.
    @MainActor private func openField(_ app: XCUIApplication, _ list: XCUIElement, _ id: String) -> (CGRect, CGRect) {
        // A fresh simulator's first keyboard shows its "slide to type" tip over the keys.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Reply raised no keyboard\n\(app.debugDescription)")
        XCTAssertTrue(list.cells[id].textViews.firstMatch.waitForExistence(timeout: 5), "Reply opened no field\n\(app.debugDescription)")
        let settled = settledField(app, list, id)
        // First, since a hardware keyboard's field moves are traced with no keyboard too.
        let keys = app.keyboards.firstMatch.frame
        XCTAssertTrue(keys.height > 150 && keys.minY < app.frame.maxY - 150,
                      "no on-screen keyboard (keys \(keys)): a hardware keyboard is connected\n\(app.debugDescription)")
        // Nothing moved for the field before the keyboard's frame came.
        let early = trace(list).filter { $0.contains(" reply ") && $0.contains("keyboard none") }
        XCTAssertTrue(early.isEmpty, "the list moved for the field before the keyboard's frame: \(early)")
        return settled
    }

    /// Two drags down, then the first row on screen with its top under the bar and its Reply in the upper
    /// half, clear of the bar (the field opens 6 pt under it and needs no move down to show): taps Reply
    /// and checks the tap moved nothing (no `restore` in the list's trace, the row's top where it was).
    /// The row, its top, the settled field and the visible area; nil after a failure.
    @MainActor private func openUnderBar(_ app: XCUIApplication, _ list: XCUIElement, _ name: String) -> (Row, CGFloat, CGRect, CGRect)? {
        for _ in 0..<2 { drag(app, list, by: 340) }
        let area = visibleArea(app)
        let half = app.frame.height * 0.5
        guard let row = placeUnderBar(app, list, area: area, where: { $0.minY > area.minY + 30 && $0.minY + 46 < half }) else {
            XCTFail("no row with its top under the bar and its Reply in the upper half\n\(app.debugDescription)")
            return nil
        }
        let rowTop = list.cells[row.id].frame.minY
        let traced = Set(trace(list))
        attach(app, "\(name)-before")

        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        let (field, keyboard) = openField(app, list, row.id)
        attach(app, "\(name)-open")
        note("\(name)-open", ["row": row.frame, "reply": row.reply ?? .zero, "field": field, "keyboard": keyboard, "list": list.frame],
             extra: "row top \(rowTop) -> \(list.cells[row.id].frame.minY)\n\(list.value as? String ?? "")")
        let moves = trace(list).filter { !traced.contains($0) && $0.contains(" restore ") }
        XCTAssertTrue(moves.isEmpty, "Reply moved the list on the tap, the row's text jumping by the field's height: \(moves)")
        assertAboveKeyboard(field, keyboard, area: area, "under the bar")
        XCTAssertEqual(list.cells[row.id].frame.minY, rowTop, accuracy: 1,
                       "Reply moved the text of a row whose top is under the bar by \(list.cells[row.id].frame.minY - rowTop) pt")
        return (row, rowTop, field, area)
    }

    /// A reply just closed on a row whose top is under the bar: nothing moved the list (no `restore` since
    /// `since`) and the row's top, with the text being read, is where it was, also after the keyboard left.
    @MainActor private func assertClosedInPlace(_ app: XCUIApplication, _ list: XCUIElement, _ id: String, rowTop: CGFloat,
                                                since: Set<String>, _ name: String) {
        settle { [list.cells[id].frame, list.frame] }
        attach(app, "\(name)-closed")
        note("\(name)-closed", ["row": list.cells[id].frame, "list": list.frame],
             extra: "row top \(rowTop) -> \(list.cells[id].frame.minY)\n\(list.value as? String ?? "")")
        let moves = trace(list).filter { !since.contains($0) && $0.contains(" restore ") }
        XCTAssertTrue(moves.isEmpty, "\(name): closing the reply moved the list, the row's text going down by the field's height: \(moves)")
        XCTAssertEqual(list.cells[id].frame.minY, rowTop, accuracy: 1,
                       "\(name): closing the reply moved the text of a row whose top is under the bar by \(list.cells[id].frame.minY - rowTop) pt")
    }

    /// Two drags down, then a row whose Reply is low on the screen (where the keyboard will be): opens its
    /// reply and checks the field came above the keyboard. The row; nil after a failure.
    @MainActor private func openLow(_ app: XCUIApplication, _ list: XCUIElement, _ name: String) -> Row? {
        for _ in 0..<2 { drag(app, list, by: 340) }
        let area = visibleArea(app)
        let low = app.frame.height * 0.72
        guard let row = place(app, list, area: area, where: { $0.minY + 46 > low })?.row else {
            XCTFail("no row with its Reply low on the screen\n\(app.debugDescription)")
            return nil
        }
        list.cells[row.id].buttons["Reply"].firstMatch.tap()
        let (field, keyboard) = openField(app, list, row.id)
        attach(app, "\(name)-open")
        assertAboveKeyboard(field, keyboard, area: area, name)
        return row
    }

    /// What the app committed and showed of the reply since `since` (its frame recorder's `shown` trace
    /// lines: the row's top, the field and the keyboard's top in the window, whenever they changed, at
    /// each commit and each display frame): no frame has the field's bottom under the keyboard's top, and
    /// the row's top only goes up (the field grows under the text being read and the list moves up for it;
    /// a frame where the row went down is the reader's text jumping). A move made and undone before a
    /// commit is never shown and passes; one that is committed or shown fails.
    @MainActor private func assertShownClear(_ list: XCUIElement, _ id: String, since: Set<String>, _ what: String) {
        let event = String(id.dropFirst("feed.row.".count))
        let shown = trace(list).filter { !since.contains($0) && $0.contains(" shown \(event) ") }
        XCTAssertFalse(shown.isEmpty, "\(what): no frame recorded (CMUX_MOBILE_FEED_SHOWN_FRAMES)")
        var lastRow: Int?
        for line in shown {
            let words = line.split(separator: " ").map(String.init)
            func after(_ key: String) -> String? { words.firstIndex(of: key).flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil } }
            guard let row = after("row").flatMap(Int.init), let bottom = after("field")?.split(separator: "-").last.flatMap({ Int($0) }) else { continue }
            if let keyboard = after("keyboard").flatMap(Int.init) {
                XCTAssertLessThanOrEqual(bottom, keyboard, "\(what): a frame shows the field under the keyboard: \(line)\n\(shown)")
            }
            if let lastRow {
                XCTAssertLessThanOrEqual(row, lastRow, "\(what): a frame shows the row's text going down (\(lastRow) -> \(row)): \(line)\n\(shown)")
            }
            lastRow = row
        }
    }

    /// The field's frame and the keyboard's, both settled. XCUITest's keyboard element is only its keys
    /// (583 pt on an iPhone 17 Pro); the keyboard UIKit reports, and the person sees, starts at its
    /// suggestion bar (539 pt), which is where the host ends the list above it. The keyboard's frame
    /// here starts at the higher of the two.
    @MainActor private func settledField(_ app: XCUIApplication, _ list: XCUIElement, _ id: String) -> (CGRect, CGRect) {
        let field = list.cells[id].textViews.firstMatch
        let keys = app.keyboards.firstMatch
        settle { [field.frame, keys.frame, list.cells[id].frame, list.frame] }
        let top = min(keys.frame.minY, list.frame.maxY)
        return (field.frame, CGRect(x: keys.frame.minX, y: top, width: keys.frame.width, height: keys.frame.maxY - top))
    }

    /// Types a word and sends it (the stress events have no chat on a Mac, so the send fails and
    /// says so under the row): the reply closes and the keyboard goes down.
    @MainActor private func send(_ app: XCUIApplication, _ list: XCUIElement, _ id: String) {
        list.cells[id].textViews.firstMatch.typeText("ok")
        let send = list.cells[id].buttons["Send reply"].firstMatch
        XCTAssertTrue(send.isHittable, "Send is not on screen\n\(app.debugDescription)")
        send.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard stayed up after the reply closed")
        settle { [list.cells[id].frame] }
    }

    /// The field whole between the bars and the keyboard, `gap` (give or take 2 pt) clear of the keyboard.
    @MainActor private func assertAboveKeyboard(_ field: CGRect, _ keyboard: CGRect, area: CGRect, _ what: String) {
        XCTAssertFalse(field.isEmpty, "\(what): no field")
        XCTAssertFalse(keyboard.isEmpty, "\(what): no keyboard")
        XCTAssertLessThanOrEqual(field.maxY, keyboard.minY - gap + 2,
                                 "\(what): the reply field (\(field.minY)-\(field.maxY)) is not \(gap) pt above the keyboard (top \(keyboard.minY))")
        XCTAssertGreaterThanOrEqual(field.minY, area.minY - 1, "\(what): the reply field's top (\(field.minY)) is under the bars (\(area.minY))")
    }

    /// 3 s after the field settled at `field`, and after one walk of the whole accessibility tree (what
    /// VoiceOver does, and what re-measured the rows above the screen), the field and its row are where
    /// they were. The wait is the window watched, not synchronization: nothing should happen in it.
    @MainActor private func assertHoldsStill(_ app: XCUIApplication, _ list: XCUIElement, _ id: String, field: CGRect, _ what: String) {
        let row = list.cells[id].frame
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "3 s with nothing moving")], timeout: 3)
        _ = app.debugDescription
        let (later, _) = settledField(app, list, id)
        let laterRow = list.cells[id].frame
        attach(app, "\(what)-3s")
        note("\(what)-3s", ["field": later, "row": laterRow], extra: "field before \(field.minY), row before \(row.minY)\n\(list.value as? String ?? "")")
        XCTAssertEqual(later.minY, field.minY, accuracy: 1, "\(what): the reply field moved \(later.minY - field.minY) pt in the 3 s after the keyboard settled")
        XCTAssertEqual(laterRow.minY, row.minY, accuracy: 1, "\(what): the row moved \(laterRow.minY - row.minY) pt in the 3 s after the keyboard settled")
    }

    // MARK: The list

    private struct Row {
        /// The cell's identifier, `feed.row.<event id>`.
        let id: String
        let frame: CGRect
        /// The footer's Reply button.
        let reply: CGRect?
    }

    /// The event rows the table shows, top to bottom, with their Reply buttons (one snapshot).
    @MainActor private func rows(_ list: XCUIElement) -> [Row] {
        guard let snap = try? list.snapshot() else { return [] }
        func reply(_ e: XCUIElementSnapshot) -> XCUIElementSnapshot? {
            if e.elementType == .button, e.label == "Reply" { return e }
            for child in e.children { if let hit = reply(child) { return hit } }
            return nil
        }
        return snap.children.compactMap { cell in
            guard cell.identifier.hasPrefix("feed.row.") else { return nil }
            return Row(id: cell.identifier, frame: cell.frame, reply: reply(cell)?.frame)
        }.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// The list's DEBUG trace (its accessibility value): what moved it, newest last, one line each.
    @MainActor private func trace(_ list: XCUIElement) -> [String] {
        (list.value as? String ?? "").split(separator: "\n").map(String.init)
    }

    /// Between the navigation bar and the tab bar.
    @MainActor private func visibleArea(_ app: XCUIApplication) -> CGRect {
        let top = app.navigationBars["Feed"].frame.maxY
        let bottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY
        return CGRect(x: 0, y: top, width: app.frame.width, height: bottom - top)
    }

    /// A row whose Reply passes `test`, with another row above it on screen (the row the list keeps
    /// in place when the tapped one grows): moves the list a little at a time until one shows.
    @MainActor private func place(_ app: XCUIApplication, _ list: XCUIElement, area: CGRect,
                                  where test: (CGRect) -> Bool) -> (anchor: Row, row: Row)? {
        for attempt in 0..<16 {
            settleRows(list)
            let shown = rows(list).filter { $0.frame.maxY > area.minY + 1 && $0.frame.minY < area.maxY }
            for (index, row) in shown.enumerated() where index > 0 {
                guard row.frame.minY > area.minY + 4, let reply = row.reply,
                      reply.minY > area.minY + 4, reply.maxY < area.maxY - 8, test(reply) else { continue }
                return (shown[0], row)
            }
            drag(app, list, by: attempt % 2 == 0 ? 130 : 90)
        }
        return nil
    }

    /// The first row on screen, its top under the bar by 16 pt or more and its Reply on screen passing
    /// `test`: moves the list a little at a time until one shows.
    @MainActor private func placeUnderBar(_ app: XCUIApplication, _ list: XCUIElement, area: CGRect,
                                          where test: (CGRect) -> Bool) -> Row? {
        for attempt in 0..<24 {
            settleRows(list)
            if let row = rows(list).first(where: { $0.frame.maxY > area.minY + 1 }), row.frame.minY < area.minY - 16,
               let reply = row.reply, reply.minY > area.minY + 4, reply.maxY < area.maxY - 8, test(reply) {
                return row
            }
            drag(app, list, by: attempt % 2 == 0 ? 60 : 45)
        }
        return nil
    }

    /// Flings the list up until its last row stops changing: that row at the list's end.
    @MainActor private func scrollToEnd(_ app: XCUIApplication, _ list: XCUIElement) -> Row? {
        var last: Row?
        for _ in 0..<14 {
            list.swipeUp(velocity: .fast)
            settleRows(list)
            let now = rows(list).last
            if let now, let last, now.id == last.id, abs(now.frame.minY - last.frame.minY) < 0.5 { return now }
            last = now
        }
        return nil
    }

    /// Moves the list by `dy` points (positive: its content goes up) with a drag held still before
    /// it lets go, so the list does not fling on. It starts in the rows' avatar gutter, left of every
    /// button: on one (Show more, the footer's) the list does not scroll, and a release there taps it.
    @MainActor private func drag(_ app: XCUIApplication, _ list: XCUIElement, by dy: CGFloat) {
        let frame = list.frame
        let y = dy > 0 ? frame.minY + frame.height * 0.7 : frame.minY + frame.height * 0.3
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + 36, dy: y))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -dy)), withVelocity: .slow,
                    thenHoldForDuration: 0.5)
    }

    @MainActor private func settleRows(_ list: XCUIElement) {
        settle { self.rows(list).map(\.frame) }
    }

    /// Waits until `read` gives the same frames on two polls in a row (the animations ended). The frames
    /// are read between waits, never inside one: on iOS 27 a query can take a second, and a waiter that
    /// ends mid-query fails the test ("Interrupted by waiter").
    @MainActor private func settle(timeout: TimeInterval = 6, _ read: () -> [CGRect]) {
        var last = read()
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "a poll apart")], timeout: 0.25)
            let now = read()
            if now == last { return }
            last = now
        }
    }

    // MARK: Evidence

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func note(_ name: String, _ frames: [String: CGRect], extra: String = "") {
        let lines = frames.keys.sorted().map { key in
            let f = frames[key] ?? .zero
            return "\(key): y \(f.minY)-\(f.maxY) x \(f.minX)-\(f.maxX)"
        }
        let text = XCTAttachment(string: (lines + [extra]).joined(separator: "\n"))
        text.name = "\(name).txt"
        text.lifetime = .keepAlways
        add(text)
        print("FEEDREPLY \(name) " + lines.joined(separator: "; "))
    }
}
