import XCTest

/// Aziz, 2026-12-17, from a recording of a Codex session on his phone: quick flicks up to the
/// session's first row left the page empty from top to bottom for 1.3 s.
///
/// After a fling UIKit carries the page past the edge and brings it back, and above the first
/// row there is nothing to draw: on this screen the first row went 298 to 459 pt down a 608 pt
/// page, and in the recording it left the page. `TerminalTopBounce` bounds how far the rows are
/// drawn from the edge and leaves the bounce itself to UIKit.
///
/// A finger (the test's) flicks a session of 400 rows up to its first row, hard, three flicks
/// in a row with no wait between them, several times, while an agent's screen redraws.
/// `TerminalScrollProbe` reads every frame: how far UIKit had the page past the first row, and
/// how far below the top the rows were drawn.
final class TerminalTopBounceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testAHardFlingIntoTheOldestRowNeverEmptiesThePage() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments += ["-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "24",
                                "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchPrefillRows", "400"]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "top-bounce-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let flooding = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [flooding], timeout: 90), .completed, "the bench never reached its flood")
        hold(1)
        keep("1-following")
        // Scrolling up is a finger moving down the page: a quick, long flick in the rows above the composer.
        func flickUp() {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)),
                       withVelocity: 9000, thenHoldForDuration: 0)
        }
        // To the first row, then into it again and again, a flick landing while the last one's
        // bounce is still out (XCUITest's waits for an idle app would space them seconds apart).
        for round in 1...4 {
            TerminalOlderRowsWhileStreamingUITests.withoutIdleWaits {
                flickUp()
                flickUp()
                flickUp()
                // The frames of the last bounce, as they come.
                if round <= 2 { for frame in 1...3 { keep("2-bounce-\(round)-\(frame)") } }
            }
            hold(1.2)
            if round == 1 { keep("3-at-the-first-row") }
            // A screen or two back down, so the next flicks arrive with speed.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                       withVelocity: 2500, thenHoldForDuration: 0)
            hold(1.2)
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        let summary = XCTAttachment(string: result.label)
        summary.name = "top-bounce-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let bounce = try XCTUnwrap(scroll["topBounce"] as? [String: Any], "no top bounce in the report")
        let band = bounce["bandPt"] as? Double ?? 0, page = bounce["pageMaxPt"] as? Double ?? 0, shown = bounce["shownMaxPt"] as? Double ?? .infinity
        let thumbFrames = bounce["thumbFrames"] as? Int ?? 0, thumbOverBar = bounce["thumbOverBarMaxPt"] as? Double ?? .infinity
        print("TOP_BOUNCE band=\(band) page=\(page) shown=\(shown) frames=\(bounce["frames"] ?? "-") thumbFrames=\(thumbFrames) thumbOverBar=\(thumbOverBar)")
        let numbers = XCTAttachment(string: "top-bounce band=\(band) page=\(page) shown=\(shown) frames=\(bounce["frames"] ?? "-") thumbFrames=\(thumbFrames) thumbOverBar=\(thumbOverBar)\n")
        numbers.name = "top-bounce-numbers"
        numbers.lifetime = .keepAlways
        add(numbers)
        XCTAssertGreaterThan(band, 200, "the band a person reads was measured")
        XCTAssertGreaterThan(bounce["frames"] as? Int ?? 0, 30, "frames with the page past the first row")
        // The flicks were hard enough: UIKit had the page further past the first row than the rows may be drawn.
        XCTAssertGreaterThan(page, band * 0.45 + 1, "UIKit's bounce reached \(page) pt of a \(band) pt band: nothing was tried")
        // And the rows never were: the first row stays in the upper half of the page.
        XCTAssertLessThanOrEqual(shown, band * 0.45 + 0.5, "the first row was drawn \(shown) pt below the top of a \(band) pt band")
        // The scroll indicator's thumb stayed under the bar through every bounce: it is in the scroll
        // view with the rows, and is not drawn higher with them.
        XCTAssertGreaterThan(thumbFrames, 30, "frames of a bounce with the scroll indicator's thumb on screen")
        XCTAssertLessThanOrEqual(thumbOverBar, 0.5, "the scroll indicator's thumb was drawn \(thumbOverBar) pt above the bar's bottom edge")
        // Nothing else of the page gave: no frame of other rows, none blank.
        for (key, stats) in scroll["phases"] as? [String: [String: Any]] ?? [:] {
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
        }
    }
}
