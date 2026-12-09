import XCTest

/// Show more on a Feed row leaves the list where it is: the row's top stays put and only what is
/// below it moves, also when that top has scrolled under the bar.
///
/// Before the fix, the list kept the row *below* the toggled one in place, so when the toggled row
/// was the first on screen (its top under the bar), expanding it pushed its top and the text being
/// read up by the new height: the viewport jumped on the tap.
///
/// It also holds for 3 s after the tap and walks the whole accessibility tree once (as VoiceOver does):
/// the toggle used to leave the rows above the screen at a flat 140 pt estimate, and that walk grew
/// them back about 2.5 s later, moving the row by hundreds of points.
final class FeedShowMoreAnchorUITests: XCTestCase {
    @MainActor
    func testShowMoreAndShowLessKeepTheRowInPlace() {
        let (app, list) = launch(stress: "60")
        guard let (row, restTop) = placeUnderBar(app, list) else { return }
        expandHolds(app, row, restTop: restTop, "")

        // Show less with the row's top still under the bar: the row's end stays near where the person
        // tapped, so its Show more is back on screen (not left far above it).
        let less = row.buttons.matching(NSPredicate(format: "label == 'Show less'")).firstMatch
        if less.isHittable {
            less.tap()
            let moreAgain = row.buttons.matching(NSPredicate(format: "label == 'Show more'")).firstMatch
            XCTAssertTrue(moreAgain.waitForExistence(timeout: 5), "row did not collapse")
            settle(row)
            attach(app, "after-show-less")
            XCTAssertTrue(moreAgain.isHittable, "Show less left the row off screen (top \(row.frame.minY))")
        }
    }

    /// Deep in the list, with rows of every height above the screen: Show more on the first row on screen
    /// keeps it in place, and still does 3 s later, after the accessibility walk measures those rows again.
    /// Without the list's own estimate for them, the toggle's update put each back to 140 pt (UIKit moved
    /// the offset to match) and the walk grew them back with no offset change: the row jumped down.
    @MainActor
    func testShowMoreDeepInTheListHoldsAfterTheWalk() {
        let (app, list) = launch(stress: "24")
        for _ in 0..<3 { drag(app, list, by: 340) }
        // Held drags a screen's half at a time: a fling could pass every row with a Show more.
        guard let (row, restTop) = placeUnderBar(app, list, scan: { self.drag(app, list, by: 300) }) else { return }
        expandHolds(app, row, restTop: restTop, "deep-")
    }

    // MARK: Steps

    @MainActor private func launch(stress: String) -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // A fixed Feed with long bodies and no live traffic: only the test moves anything.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = stress
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on", "-cmux-mobile-no-restore"]
        app.launch()
        _ = feedChipsAfterSetup(app)

        // The Finished filter: plain events only (no ask cards), most with long bodies.
        app.buttons["Finished"].firstMatch.tap()
        let list = app.tables["feed.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        return (app, list)
    }

    /// A row with a Show more, its top 30 pt under the bar with its Show more still on screen: the first
    /// row on screen, partly read, the case that jumped (the list kept the row after it, so the growing
    /// row pushed its own top up). Its cell and where its top rests.
    @MainActor private func placeUnderBar(_ app: XCUIApplication, _ list: XCUIElement,
                                          scan: (() -> Void)? = nil) -> (XCUIElement, CGFloat)? {
        let barBottom = app.navigationBars["Feed"].frame.maxY
        let tabBarTop = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : list.frame.maxY
        // The floating New Workspace (compose) button sits at the bottom trailing corner, above the tab
        // bar: the list's usable bottom is its top (as #66553 has it), so a Show more under it is never
        // the one tapped.
        let compose = app.buttons["workspaces.new"].firstMatch
        let listBottom = compose.exists ? min(tabBarTop, compose.frame.minY) : tabBarTop
        let under: CGFloat = 30
        // One snapshot of the table per look (frames for every cell in one query).
        func pick() -> (id: String, top: CGFloat)? {
            guard let snap = try? list.snapshot() else { return nil }
            for cell in snap.children where cell.identifier.hasPrefix("feed.row.") {
                func find(_ e: XCUIElementSnapshot) -> XCUIElementSnapshot? {
                    if e.elementType == .button, e.label == "Show more" { return e }
                    for child in e.children { if let hit = find(child) { return hit } }
                    return nil
                }
                guard let more = find(cell) else { continue }
                let top = cell.frame.minY
                if top > barBottom + 20, top - under + (more.frame.maxY - top) < listBottom - 40 { return (cell.identifier, top) }
            }
            return nil
        }
        var found = pick()
        for _ in 0..<15 where found == nil {
            if let scan { scan() } else { app.swipeUp(velocity: .slow) }
            found = pick()
        }
        guard let found else {
            XCTFail("no row with Show more on screen\n\(app.debugDescription)")
            return nil
        }
        let row = list.cells[found.id]
        // A held drag has no fling: the list stops where the finger does. It starts in the rows' avatar
        // gutter: on a button (Show more spans the text column, the footer's buttons, the New Workspace button
        // over the list's corner) the list does not scroll, and a release there taps it.
        for _ in 0..<3 {
            let drag = row.frame.minY - (barBottom - under)
            if abs(drag) < 3 { break }
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: list.frame.minX + Self.gutter, dy: tabBarTop - 60))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -drag)), withVelocity: .slow,
                        thenHoldForDuration: 0.6)
            settle(row)
        }
        let restTop = row.frame.minY
        XCTAssertEqual(restTop, barBottom - under, accuracy: 12, "could not place the row under the bar")
        return (row, restTop)
    }

    /// Show more on `row`: its top stays at `restTop`, and still does 3 s later, after one walk of the whole
    /// accessibility tree. The wait is the window watched, not synchronization: nothing should move in it.
    @MainActor private func expandHolds(_ app: XCUIApplication, _ row: XCUIElement, restTop: CGFloat, _ prefix: String) {
        let rowMore = row.buttons.matching(NSPredicate(format: "label == 'Show more'")).firstMatch
        XCTAssertTrue(rowMore.isHittable, "Show more not on screen after placing the row (top \(restTop))\n\(app.debugDescription)")
        attach(app, "\(prefix)before-show-more")

        rowMore.tap()
        let less = row.buttons.matching(NSPredicate(format: "label == 'Show less'")).firstMatch
        XCTAssertTrue(less.waitForExistence(timeout: 5), "row did not expand")
        settle(row)
        attach(app, "\(prefix)after-show-more")
        XCTAssertEqual(row.frame.minY, restTop, accuracy: 1, "Show more moved the row's top")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "3 s with nothing moving")], timeout: 3)
        _ = app.debugDescription
        settle(row)
        attach(app, "\(prefix)after-show-more-3s")
        XCTAssertEqual(row.frame.minY, restTop, accuracy: 1,
                       "the row moved \(row.frame.minY - restTop) pt in the 3 s after Show more, once the rows above were measured again")
    }

    /// Where drags start: the rows' avatar gutter, left of every button (an avatar takes no touch).
    private static let gutter: CGFloat = 36

    /// Moves the list by `dy` points (its content goes up) with a drag held still before it lets go, so
    /// the list does not fling on.
    @MainActor private func drag(_ app: XCUIApplication, _ list: XCUIElement, by dy: CGFloat) {
        let frame = list.frame
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + Self.gutter, dy: frame.minY + frame.height * 0.7))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -dy)), withVelocity: .slow,
                    thenHoldForDuration: 0.5)
    }

    /// Waits until the row's frame stops changing (the resize animation ended). The frame is read between
    /// waits, never inside one: on iOS 27 a query can take a second, and a waiter that ends mid-query
    /// fails the test ("Interrupted by waiter").
    @MainActor private func settle(_ row: XCUIElement) {
        var last = row.frame
        for _ in 0..<15 {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "a frame apart")], timeout: 0.2)
            let now = row.frame
            if now == last { return }
            last = now
        }
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
