import UIKit
import XCTest

/// cmux Wrapped (Settings → cmux Wrapped) on the DEBUG fixture year (`-cmux-mobile-wrapped-fixture`): every card
/// in light and dark, at the default and the largest accessibility text size, the day-one deck of a new
/// account, the unreachable screen, and one played-through tour. Each capture is a screenshot attachment
/// named `wrapped~<case>~<nn>-<card>`; `testTour` marks `WRAPPED clip=tour event=start|end t=EPOCH` so a `video`
/// run's recording cuts into the flow (`cmux-next-ios-sim.sh test ui=WrappedUITests video`).
final class WrappedUITests: XCTestCase {
    private static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    private static let fullDeck = ["intro", "agents", "turns", "rhythm", "busiestDay", "streak", "clock", "projects",
                                   "harnesses", "models", "pullRequests", "firstChat", "setup", "summary"]

    override func setUp() { continueAfterFailure = true }

    @MainActor
    private func launch(fixture: String, look: XCUIDevice.Appearance, paused: Bool = true, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "settings", "-cmux-mobile-wrapped",
                                "-cmux-mobile-wrapped-fixture", fixture] + (paused ? ["-cmux-mobile-wrapped-paused"] : []) + extra
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        return app
    }

    /// Waits for the story (its close button), then for the fixture's read and the first card's entrance.
    @MainActor
    @discardableResult
    private func story(_ app: XCUIApplication) -> Bool {
        let pause = app.buttons["wrapped.pause"]
        guard pause.waitForExistence(timeout: 40) else {
            XCTFail("no Wrapped story\n\(app.debugDescription)")
            return false
        }
        // The cards' entrance animations have no signal to wait on.
        Self.settle(2.2)
        return true
    }

    @MainActor func testCardsDark() { captureDeck(look: .dark, name: "dark", extra: []) }
    @MainActor func testCardsLight() { captureDeck(look: .light, name: "light", extra: []) }
    @MainActor func testCardsLargestTextDark() { captureDeck(look: .dark, name: "ax-dark", extra: Self.largestText) }
    @MainActor func testCardsLargestTextLight() { captureDeck(look: .light, name: "ax-light", extra: Self.largestText) }

    /// A new account: no session this year, so the day-one deck (intro, day one, setup, share card).
    @MainActor func testNewAccount() {
        for (look, name) in [(XCUIDevice.Appearance.dark, "empty-dark"), (.light, "empty-light")] {
            let app = launch(fixture: "empty", look: look)
            guard story(app) else { app.terminate(); continue }
            walk(app, cards: ["intro", "fresh", "setup", "summary"], name: name)
            XCTAssertTrue(app.buttons["wrapped.share"].waitForExistence(timeout: 5), "\(name): no Share on the share card")
            app.terminate()
        }
    }

    /// No Mac could be read: the reason, retried on its own (no Try Again), never a card with made-up numbers.
    @MainActor func testUnreachable() {
        for (look, name) in [(XCUIDevice.Appearance.dark, "unreachable-dark"), (.light, "unreachable-light")] {
            let app = launch(fixture: "unreachable", look: look)
            XCTAssertTrue(app.otherElements["wrapped.unreachable"].waitForExistence(timeout: 30), "\(name): no unreachable screen")
            XCTAssertFalse(app.buttons["wrapped.retry"].exists, "\(name): a Try Again button")
            XCTAssertFalse(app.buttons["wrapped.pause"].exists, "\(name): a story with no Mac read")
            Self.settle(1)
            capture(name: "wrapped~\(name)~00-unreachable")
            app.terminate()
        }
    }

    /// The whole flow as a person sees it: cards advance on their own, a tap moves on, the share card ends it,
    /// Replay starts over, Close leaves.
    @MainActor func testTour() {
        let app = launch(fixture: "full", look: .dark, paused: false)
        let close = app.buttons["wrapped.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 40), "no Wrapped")
        mark("start")
        // Two cards on their own (7 s each), then tap through the rest at a reading pace.
        Self.settle(15)
        for _ in 0..<14 where !app.buttons["wrapped.share"].exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55)).tap()
            Self.settle(3.2)
        }
        XCTAssertTrue(app.buttons["wrapped.share"].waitForExistence(timeout: 10), "the tour never reached the share card")
        Self.settle(2)
        capture(name: "wrapped~tour~share")
        app.buttons["wrapped.replay"].tap()
        Self.settle(3)
        capture(name: "wrapped~tour~replayed")
        close.tap()
        XCTAssertTrue(app.buttons["settings.wrapped"].waitForExistence(timeout: 10), "Close did not go back to Settings")
        Self.settle(1)
        capture(name: "wrapped~tour~settings-row")
        mark("end")
        app.terminate()
    }

    /// Going back: a left tap and a right swipe each go one card back, a left swipe forward, and the share
    /// card (whose taps are its buttons') still goes back on a left tap and a right swipe.
    @MainActor func testBackward() {
        let app = launch(fixture: "full", look: .dark)
        guard story(app) else { app.terminate(); return }
        let progress = app.otherElements["wrapped.progress"]
        func at(_ card: Int, _ why: String) {
            let want = "Card \(card) of \(Self.fullDeck.count)"
            let shown = NSPredicate(format: "label == %@", want)
            let wait = XCTNSPredicateExpectation(predicate: shown, object: progress)
            XCTAssertEqual(XCTWaiter().wait(for: [wait], timeout: 5), .completed, "\(why): want \(want), shown \(progress.label)")
            Self.settle(0.8)
        }
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.6))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.6))
        right.tap(); at(2, "tap right")
        right.tap(); at(3, "tap right again")
        left.tap(); at(2, "tap left")
        app.swipeRight(); at(1, "swipe right")
        left.tap(); at(1, "tap left on the first card")
        app.swipeLeft(); at(2, "swipe left")
        capture(name: "wrapped~backward~01-agents")
        app.terminate()

        let end = launch(fixture: "full", look: .dark, extra: ["-cmux-mobile-wrapped-card", "summary"])
        // The share card has no Pause, so its Share button is the sign the story opened.
        guard end.buttons["wrapped.share"].waitForExistence(timeout: 40) else {
            XCTFail("no share card\n\(end.debugDescription)")
            end.terminate()
            return
        }
        Self.settle(1.5)
        let endProgress = end.otherElements["wrapped.progress"]
        end.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.45)).tap()
        let back = NSPredicate(format: "label == %@", "Card \(Self.fullDeck.count - 1) of \(Self.fullDeck.count)")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: back, object: endProgress)], timeout: 5),
                       .completed, "a left tap on the share card did not go back: \(endProgress.label)")
        Self.settle(1)
        capture(name: "wrapped~backward~02-from-share")
        end.terminate()
    }

    @MainActor
    private func captureDeck(look: XCUIDevice.Appearance, name: String, extra: [String]) {
        let app = launch(fixture: "full", look: look, extra: extra)
        guard story(app) else { app.terminate(); return }
        walk(app, cards: Self.fullDeck, name: name)
        // Share shows once the share image is rendered, after the card's first frame.
        XCTAssertTrue(app.buttons["wrapped.share"].waitForExistence(timeout: 10), "\(name): the deck did not end on the share card")
        app.terminate()
    }

    /// Captures each card, tapping the right side to move on (the story is paused, so nothing moves by itself).
    @MainActor
    private func walk(_ app: XCUIApplication, cards: [String], name: String) {
        for (position, card) in cards.enumerated() {
            capture(name: String(format: "wrapped~%@~%02d-%@", name, position, card))
            guard position < cards.count - 1 else { break }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.6)).tap()
            Self.settle(2.4)
        }
    }

    @MainActor
    private func capture(name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func mark(_ event: String) {
        let line = "WRAPPED clip=tour event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "wrapped-clip-\(event)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
