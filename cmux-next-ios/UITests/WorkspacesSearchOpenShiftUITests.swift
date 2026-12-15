import XCTest

/// Aziz, 2026-12-15, on his iPhone: "opening search causes a weird vertical shift". With the
/// Workspaces list at its top and the search drawer out, a tap on the field slid the bar away and
/// the rows ran up past the field, under the status bar, then snapped back down about a third of a
/// second later.
///
/// Opening (and closing) the search may move the rows only with the field: the rows' gap under the
/// field stays the same at rest, and no sample on the way puts a row past where it ends (no
/// overshoot and snap back). Light and dark; each moment is attached, the run's video is the
/// frame-by-frame proof.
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
        let first = firstRow(app)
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
        let fieldBefore = field.frame
        let rowBefore = row.frame.minY
        XCTAssertGreaterThan(fieldBefore.height, 20, "the drawer is out: \(fieldBefore)")
        attach(app, "search-shift-\(look)-1-before")

        // Open: tap the field and read the row as often as the test can while the bar slides away.
        let rest = ledger(app).last
        let openMark = rest?.ms ?? -1
        let restGap = CGFloat(rest.map { $0.rows - $0.field } ?? 0)
        field.tap()
        let opening = samples(row, seconds: 1.4)
        settle(0.6)
        attach(app, "search-shift-\(look)-2-open")
        let fieldOpen = field.frame
        let rowOpen = row.frame.minY
        let gapBefore = rowBefore - fieldBefore.maxY
        let gapOpen = rowOpen - fieldOpen.maxY
        let note = "field \(fieldBefore) -> \(fieldOpen); row \(rowBefore) -> \(rowOpen); samples \(opening.map { Int($0.rounded()) })"
        add(XCTAttachment(string: "open \(look): \(note)"))
        XCTAssertEqual(gapOpen, gapBefore, accuracy: 1, "\(look): opening search moved the rows against the field: \(note)")
        if let lowest = opening.min() {
            XCTAssertGreaterThanOrEqual(lowest, rowOpen - 1,
                                        "\(look): opening search ran the rows \(rowOpen - lowest) pt past where they rest, then back: \(note)")
        }
        if let highest = opening.max() {
            XCTAssertLessThanOrEqual(highest, rowBefore + 1, "\(look): opening search pushed the rows down first: \(note)")
        }

        let openFrames = drawn(app, since: openMark)
        add(XCTAttachment(string: "open \(look) ledger: \(openFrames.map(\.text).joined(separator: ";"))"))
        checkFrames(openFrames, restGap: restGap, "\(look): opening search")

        // Close: the field's own close button; the rows go back where they were, with no detour.
        let close = app.buttons.matching(NSPredicate(format: "label ==[c] 'Cancel' OR label ==[c] 'Close' OR identifier ==[c] 'Cancel'")).firstMatch
        XCTAssertTrue(close.exists, "the search's close button\n\(app.debugDescription)")
        let closeMark = drawnLast(app)
        close.tap()
        let closing = samples(row, seconds: 1.4)
        settle(0.6)
        attach(app, "search-shift-\(look)-3-closed")
        let rowClosed = row.frame.minY
        let closeNote = "row \(rowOpen) -> \(rowClosed) (before \(rowBefore)); samples \(closing.map { Int($0.rounded()) })"
        add(XCTAttachment(string: "close \(look): \(closeNote)"))
        if let lowest = closing.min() {
            XCTAssertGreaterThanOrEqual(lowest, min(rowOpen, rowClosed) - 1, "\(look): closing search ran the rows up first: \(closeNote)")
        }
        if let highest = closing.max() {
            XCTAssertLessThanOrEqual(highest, max(rowOpen, rowClosed) + 1, "\(look): closing search ran the rows past where they rest: \(closeNote)")
        }
        let closeFrames = drawn(app, since: closeMark)
        add(XCTAttachment(string: "close \(look) ledger: \(closeFrames.map(\.text).joined(separator: ";"))"))
        checkFrames(closeFrames, restGap: restGap, "\(look): closing search")
        app.terminate()
    }

    /// One drawn frame from the app's readout (`search.ledger`): ms, the rows' top and the field's
    /// bottom in window points, the list's offset and top inset.
    struct Frame {
        var ms: Int, rows: Int, field: Int, offset: Int, top: Int
        var text: String { "\(ms),\(rows),\(field),\(offset),\(top)" }
    }

    /// Every drawn frame the field showed in: the rows' top never runs above where it rests under the
    /// field (the jump: the rows ran up under the bar and the status bar, then snapped back).
    private func checkFrames(_ frames: [Frame], restGap: CGFloat, _ what: String) {
        let shown = frames.filter { $0.field >= 0 }
        XCTAssertGreaterThan(shown.count, 3, "\(what): the readout drew no frames with the field")
        let worst = shown.min { $0.rows - $0.field < $1.rows - $1.field }
        if let worst {
            let gap = CGFloat(worst.rows - worst.field)
            XCTAssertGreaterThanOrEqual(gap, restGap - 2,
                                        "\(what): at \(worst.ms) ms the rows were drawn \(Int(restGap - gap)) pt up under the field "
                                            + "(rows' top \(worst.rows), field's bottom \(worst.field)); frames \(frames.map(\.text))")
        }
    }

    @MainActor
    private func ledger(_ app: XCUIApplication) -> [Frame] {
        let element = app.descendants(matching: .any)["search.ledger"]
        guard element.exists, let raw = element.value as? String,
              let trace = raw.components(separatedBy: "trace=").last else { return [] }
        return trace.split(separator: ";").compactMap { step in
            let v = step.split(separator: ",").compactMap { Int($0) }
            return v.count == 5 ? Frame(ms: v[0], rows: v[1], field: v[2], offset: v[3], top: v[4]) : nil
        }
    }

    /// The readout's last frame time (the mark a later read starts after).
    @MainActor
    private func drawnLast(_ app: XCUIApplication) -> Int { ledger(app).last?.ms ?? -1 }

    @MainActor
    private func drawn(_ app: XCUIApplication, since mark: Int) -> [Frame] { ledger(app).filter { $0.ms > mark } }

    @MainActor
    private func firstRow(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.'")).firstMatch
    }

    /// The row's top, read back to back for `seconds`.
    @MainActor
    private func samples(_ row: XCUIElement, seconds: TimeInterval) -> [CGFloat] {
        var values: [CGFloat] = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            values.append(row.frame.minY)
        }
        return values
    }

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
