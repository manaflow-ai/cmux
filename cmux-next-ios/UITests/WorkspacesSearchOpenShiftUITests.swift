import XCTest

/// Aziz, 2026-12-15, on his iPhone: "opening search causes a weird vertical shift". With the
/// Workspaces list at its top and the search drawer out, a tap on the field slid the bar away and
/// the rows ran up past the field, under the status bar, then snapped back down about a third of a
/// second later.
///
/// Opening (and closing) the search moves the rows only with the field: in every frame drawn on the
/// way (the app's DEBUG readout, `SearchDrawerLedger`), the rows' gap under the field stays between
/// its rest before and its rest after. With the keyboard up, the list's bottom inset keeps its last
/// rows above it. Light and dark; each moment is attached, the run's video is the frame-by-frame proof.
final class WorkspacesSearchOpenShiftUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testOpeningAndClosingSearchKeepsRowsUnderTheFieldDark() { check(look: "dark") }
    @MainActor func testOpeningAndClosingSearchKeepsRowsUnderTheFieldLight() { check(look: "light") }

    @MainActor
    private func check(look: String) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The app's frame-by-frame readout of the rows and the field (DEBUG): XCUITest's own reads
        // wait for the app to go idle and never see a jump that comes back within a third of a second.
        app.launchEnvironment["CMUX_MOBILE_SEARCH_LEDGER"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look]
        app.launch()
        app.passFirstRunSetup()
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'MobileWorkspaceRow-'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 30), "a workspace row\n\(app.debugDescription)")
        // One row, by its identifier, through the whole check.
        let row = app.buttons[first.identifier]

        // The drawer out with the list at its top, as on Aziz's phone: a pull from the top.
        let field = app.searchFields.firstMatch
        if !(field.exists && field.frame.height > 20) {
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the search field\n\(app.debugDescription)")
        settle(1.5)
        XCTAssertGreaterThan(field.frame.height, 20, "the drawer is out: \(field.frame)")
        let rowBefore = row.frame.minY
        attach(app, "search-shift-\(look)-1-before")

        // Open: a tap on the field; the bar slides away and the keyboard comes up.
        let openMark = drawnLast(app)
        field.tap()
        settle(2)
        attach(app, "search-shift-\(look)-2-open")
        let opening = drawn(app, since: openMark)
        add(XCTAttachment(string: "open \(look) ledger: \(opening.map(\.text).joined(separator: ";"))"))
        checkFrames(opening, before: rest(app, before: openMark), "\(look): opening search")
        // The keyboard covers the window's bottom: the list's last rows can still scroll up above it.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists, "\(look): the keyboard is up for the search\n\(app.debugDescription)")
        if keyboard.exists, let open = opening.last, open.more.count >= 5 {
            let covered = app.windows.firstMatch.frame.maxY - keyboard.frame.minY
            XCTAssertGreaterThanOrEqual(CGFloat(open.more[4]), covered - 1,
                                        "\(look): the list's content ends \(open.more[4]) pt above the window's bottom, under the keyboard (\(covered) pt)")
        }

        // Close: the field's own close button; the rows go back where they were.
        let close = app.buttons.matching(NSPredicate(format: "label ==[c] 'Cancel' OR label ==[c] 'Close' OR identifier ==[c] 'Cancel'")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 3), "the search's close button\n\(app.debugDescription)")
        let closeMark = drawnLast(app)
        close.tap()
        settle(2)
        attach(app, "search-shift-\(look)-3-closed")
        let closing = drawn(app, since: closeMark)
        add(XCTAttachment(string: "close \(look) ledger: \(closing.map(\.text).joined(separator: ";"))"))
        checkFrames(closing, before: rest(app, before: closeMark), "\(look): closing search")
        XCTAssertEqual(row.frame.minY, rowBefore, accuracy: 1, "\(look): after closing search the rows are not back where they were")
        app.terminate()
    }

    /// One drawn frame from the app's readout (`search.ledger`): ms, the rows' top and the field's
    /// bottom in window points, the list's offset and top inset.
    struct Frame {
        var ms: Int, rows: Int, field: Int, offset: Int, top: Int
        /// The rest of the readout's fields (where the list and its superview sat), as text.
        var more: [Int] = []
        var text: String { ([ms, rows, field, offset, top] + more).map(String.init).joined(separator: ",") }
    }

    /// Every drawn frame of the move: the rows' gap under the field stays between where it rested
    /// before and where it rests after (2 pt either side). The jump (iOS 27): the rows were drawn
    /// 164 pt up, under the bar and the status bar, for about 0.3 s, then snapped back down.
    private func checkFrames(_ frames: [Frame], before: Frame?, _ what: String) {
        let shown = frames.filter { $0.field >= 0 }
        XCTAssertGreaterThan(shown.count, 3, "\(what): the readout drew no frames with the field")
        guard let before, before.field >= 0, let after = shown.last else { return XCTFail("\(what): no rest frame in the readout") }
        let ends = [before.rows - before.field, after.rows - after.field]
        let low = ends.min()! - 2, high = ends.max()! + 2
        let outside = shown.filter { $0.rows - $0.field < low || $0.rows - $0.field > high }
        let worst = outside.max { abs($0.rows - $0.field - ends[0]) < abs($1.rows - $1.field - ends[0]) }
        XCTAssertNil(worst, "\(what): \(outside.count) frame(s) drew the rows off the field: at \(worst?.ms ?? 0) ms the rows' top was "
            + "\(worst?.rows ?? 0) under a field ending at \(worst?.field ?? 0) (gap \((worst?.rows ?? 0) - (worst?.field ?? 0)) pt; at rest "
            + "\(ends[0]) before, \(ends[1]) after); rest \(before.text); frames \(frames.map(\.text))")
    }

    /// The readout's last frame at or before `mark`: where the rows rested.
    @MainActor
    private func rest(_ app: XCUIApplication, before mark: Int) -> Frame? { ledger(app).last { $0.ms <= mark } }

    @MainActor
    private func ledger(_ app: XCUIApplication) -> [Frame] {
        let element = app.descendants(matching: .any)["search.ledger"]
        guard element.exists, let raw = element.value as? String,
              let trace = raw.components(separatedBy: "trace=").last else { return [] }
        return trace.split(separator: ";").compactMap { step in
            let v = step.split(separator: ",").compactMap { Int($0) }
            return v.count >= 5 ? Frame(ms: v[0], rows: v[1], field: v[2], offset: v[3], top: v[4], more: Array(v.dropFirst(5))) : nil
        }
    }

    /// The readout's last frame time (the mark a later read starts after).
    @MainActor
    private func drawnLast(_ app: XCUIApplication) -> Int { ledger(app).last?.ms ?? -1 }

    @MainActor
    private func drawn(_ app: XCUIApplication, since mark: Int) -> [Frame] { ledger(app).filter { $0.ms > mark } }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
