import XCTest

/// The "N new" pill takes every tap on it, and the jump it starts always lands at the top.
///
/// Before the fix, a tap on the pill's glass edge (outside its icon and text) fell through to the
/// Feed row under it and opened that row, and a second quick tap (the pill vanished at the first)
/// landed on a row mid-jump: it opened that row and stopped the jump short of the top.
///
/// Not in the FlowSuite flow `feed-new-pill-lands-at-top` yet: it passes on stock simulators only, as every
/// slim run was killed for memory by the base's WebContent growth (cmux#69446 bounds it; the flow adds
/// this class back then, REGRESSIONS-2026-11.md row 24). The many-unseen test, which fails on the base
/// too, is in ``FeedNewPillManyUnseenUITests``.
final class FeedNewPillTapUITests: FeedNewPillCase {
    /// A tap near each edge of the pill, where its glass shows but its label does not.
    @MainActor
    func testNewPillEdgeTapsJumpToTop() {
        let (app, all, topFrame) = launchFeed(liveHz: 3)
        let edges: [(String, CGVector)] = [("left", CGVector(dx: 0.05, dy: 0.5)), ("top", CGVector(dx: 0.5, dy: 0.1)),
                                           ("right", CGVector(dx: 0.95, dy: 0.5)), ("bottom", CGVector(dx: 0.5, dy: 0.9))]
        for (round, (name, offset)) in edges.enumerated() {
            let pill = scrollAway(app, all, round: round, swipes: 12)
            attach(app, "\(name)-before-tap")
            pill.coordinate(withNormalizedOffset: offset).tap()
            assertLandedAtTop(app, all, topFrame, "\(name) edge")
            attach(app, "\(name)-after-tap")
        }
    }

    /// Two quick taps on the pill: the second must not reach a row while the list moves.
    @MainActor
    func testNewPillDoubleTapLandsAtTopAndOpensNothing() {
        let (app, all, topFrame) = launchFeed(liveHz: 3)
        for round in 0..<3 {
            let pill = scrollAway(app, all, round: round, swipes: 30)
            attach(app, "double\(round)-before-tap")
            pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
            assertLandedAtTop(app, all, topFrame, "double tap \(round)")
            attach(app, "double\(round)-after-tap")
        }
    }

    /// The whole Feed (All), as on Aziz's phone: tall rows (permission cards with long commands,
    /// questions, code and table cards) above a reader far down, and live rows arriving on top.
    /// The jump ends with the list's first row flush at the top and the pill gone once it holds. Before
    /// the fix, 2 of 4 taps stopped 454 and about 669 pt short, the pill already gone: the jump called
    /// itself landed when the offset touched the top, and UIKit then moved the offset down as it
    /// measured the tall rows it had only estimated. (The other tests here use Finished: short rows only.)
    @MainActor
    func testNewPillOverTallRowsLandsFlushAtTop() {
        let (app, all, topFrame) = launchFeed(liveHz: 3, filter: "All")
        for round in 0..<3 {
            let pill = scrollAway(app, all, round: round, swipes: 40)
            attach(app, "tall\(round)-before-tap")
            pill.tap()
            assertLandedAtTop(app, all, topFrame, "tall rows \(round)")
            attach(app, "tall\(round)-after-tap")
        }
    }
}

/// Many unseen events wait above the reader. Not in the FlowSuite flow, since it fails on the base too:
/// each long accessibility snapshot of the Feed builds off-screen rows, each web body past the 12 pooled
/// web views starts its own WebContent process, and the simulator runs out of memory.
final class FeedNewPillManyUnseenUITests: FeedNewPillCase {
    /// Many unseen events wait above the reader (the person's suspicion): the jump still lands at the top.
    @MainActor
    func testNewPillWithManyUnseenAboveLandsAtTop() {
        let (app, all, topFrame) = launchFeed(liveHz: 4)
        for round in 0..<3 {
            let pill = scrollAway(app, all, round: round, swipes: 8)
            // A new event a second arrives above: wait until a lot are waiting. (Faster live rates starve
            // the list's off-main row layout on a simulator: it shows no change at all.)
            let many = NSPredicate { _, _ in
                guard pill.exists, let count = pill.label.split(separator: " ").compactMap({ Int($0) }).first else { return false }
                return count >= 25
            }
            let wait = expectation(for: many, evaluatedWith: nil)
            wait.expectationDescription = "round \(round): 25 new events above"
            XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 90), .completed, "round \(round): pill says \(pill.label)")
            attach(app, "many\(round)-before-tap")
            pill.tap()
            assertLandedAtTop(app, all, topFrame, "many unseen \(round)")
            attach(app, "many\(round)-after-tap")
        }
    }
}

/// The pill tests' launch, scroll and landing checks.
class FeedNewPillCase: XCTestCase {
    /// `filter`: the chip to show. Finished (the default) is plain events only; the rig's live responses
    /// arrive on top, above the reader, as the pill counts them. All adds the asks and their tall cards.
    @MainActor
    func launchFeed(liveHz: Int, filter: String = "Finished") -> (XCUIApplication, XCUIElement, CGRect) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "300"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "\(liveHz)"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"] + feedSwitchOn
        app.launch()
        let all = feedChipsAfterSetup(app)
        app.buttons[filter].firstMatch.tap()
        return (app, all, all.frame)
    }

    @MainActor
    func scrollAway(_ app: XCUIApplication, _ all: XCUIElement, round: Int, swipes: Int) -> XCUIElement {
        for _ in 0..<swipes { app.swipeUp(velocity: .fast) }
        XCTAssertFalse(all.isHittable, "round \(round): did not scroll away from the top")
        let pill = app.buttons["feed.newPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 30), "round \(round): no new pill")
        return pill
    }

    /// The Feed is still the screen shown (no row opened) and its chips are back where they were at launch.
    /// The waits are long: with live rows and web bodies, each XCUITest snapshot of the Feed takes seconds.
    @MainActor
    func assertLandedAtTop(_ app: XCUIApplication, _ all: XCUIElement, _ topFrame: CGRect, _ what: String) {
        let landed = NSPredicate { _, _ in all.exists && abs(all.frame.minY - topFrame.minY) < 1 }
        let wait = expectation(for: landed, evaluatedWith: nil)
        wait.expectationDescription = "\(what): Feed at its top"
        let result = XCTWaiter.wait(for: [wait], timeout: 60)
        let trace = app.collectionViews["feed.list"].value as? String ?? ""
        attachText("\(what)-jump-trace", trace)
        XCTAssertEqual(result, .completed, "\(what): chips at \(all.exists ? "\(all.frame)" : "gone"), expected \(topFrame)\n\(trace)")
        // It stays there while new events keep arriving (a few seconds of live traffic): before the
        // fix the list could still think it was mid-list and pushed itself down by each new event.
        let live = XCTestExpectation(description: "live events arrive")
        live.isInverted = true
        _ = XCTWaiter.wait(for: [live], timeout: 4)
        XCTAssertEqual(all.frame.minY, topFrame.minY, accuracy: 1,
                       "\(what): pushed off the top by new events\n\(app.collectionViews["feed.list"].value as? String ?? "")")
        // A full accessibility walk asks every row's frame, so the table asks heights it had only
        // estimated: rows it had reset to the 140 pt estimate grew back in it with no offset kept, and
        // the list jumped (cmux#66322). The list is still at its top after one.
        _ = app.debugDescription
        XCTAssertEqual(all.frame.minY, topFrame.minY, accuracy: 1,
                       "\(what): moved off the top by an accessibility walk\n\(app.collectionViews["feed.list"].value as? String ?? "")")
        XCTAssertTrue(app.navigationBars["Feed"].exists, "\(what): a row opened instead of the Feed staying shown")
        // Back to the Feed for the next round when a row opened.
        let back = app.navigationBars.buttons.firstMatch
        if !app.navigationBars["Feed"].exists, back.exists { back.tap() }
        // The pill leaves with a short transition.
        XCTAssertTrue(app.buttons["feed.newPill"].waitForNonExistence(timeout: 10), "\(what): pill still shown at the top")
    }

    @MainActor func attachText(_ name: String, _ text: String) {
        let note = XCTAttachment(string: text)
        note.name = name
        note.lifetime = .keepAlways
        add(note)
    }

    @MainActor func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

/// The launch arguments that turn on the Feed's DEV switch (`features.feed`, off by default: the Feed tab is
/// hidden until it is on, as `cmux-dev://switch?name=features.feed&value=on` turns it on by hand), in the form
/// `DevSwitches.prepareAtLaunch` reads (`-devswitch.<name> <value>`). Every UI test that opens the Feed
/// launches with them, right after `-cmux-mobile-tab feed`.
let feedSwitchOn = ["-devswitch.features.feed", "on"]

/// Past the setup screens to the Feed: taps through first-run setup whenever a page shows
/// (it can appear after a slow launch), until the Feed's chips are there.
@MainActor func feedChipsAfterSetup(_ app: XCUIApplication, timeout: TimeInterval = 60) -> XCUIElement {
    let all = app.buttons["All"].firstMatch
    let ready = NSPredicate { _, _ in
        if all.exists { return true }
        app.tapFirstRunSetupPage()
        return false
    }
    let wait = XCTNSPredicateExpectation(predicate: ready, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: timeout), .completed, "Feed chips\n\(app.debugDescription)")
    return all
}
