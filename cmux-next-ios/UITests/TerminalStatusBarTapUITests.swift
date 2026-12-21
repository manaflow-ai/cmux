import XCTest

/// Aziz, 2026-12-21, from a recording of a Codex session on his phone: a tap on the status bar
/// (the system's scroll to the top) left the page empty for 6 frames, then showed 12 frames of
/// rows that were not where they belong, before the first rows came.
///
/// UIKit's own scroll to the top crosses the whole session in 0.4 s: 7,000 pt in its first
/// frame with 3,100 rows held. No frame of rows can be asked for and drawn at that pace. The
/// screen takes the page to the first row itself (`EdgeGlide`, as Jump to bottom takes it to
/// the last): the frame of the first rows, then a short glide onto them.
///
/// A session of 3,000 rows follows an agent's redraws. The status bar is tapped, the page rests
/// at the first row, Jump to bottom takes it back, three times. `TerminalScrollProbe` reads
/// every frame: none is blank, none shows rows where they do not belong, and the page rests at
/// the first row after each tap.
final class TerminalStatusBarTapUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testATapOnTheStatusBarGoesToTheFirstRowWithEveryFrameDrawn() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments += ["-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "34",
                                "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchPrefillRows", "3000"]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "status-bar-tap-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let flooding = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [flooding], timeout: 120), .completed, "the bench never reached its flood")
        hold(1)
        keep("1-following")
        let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        let hasBar = bar.waitForExistence(timeout: 2)
        for round in 1...3 {
            TerminalOlderRowsWhileStreamingUITests.withoutIdleWaits {
                if hasBar { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
                // The frames of the jump, as they come.
                if round == 1 { for frame in 1...3 { keep("2-on-the-way-\(frame)") } }
            }
            hold(1.5)
            if round == 1 { keep("3-at-the-first-row") }
            let jump = app.buttons["Jump to bottom"].firstMatch
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "round \(round): no Jump to bottom after the tap: the page did not leave the end")
            if jump.exists { jump.tap() }
            hold(1.5)
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        let summary = XCTAttachment(string: result.label)
        summary.name = "status-bar-tap-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let first = try XCTUnwrap(scroll["firstRow"] as? [String: Any], "no first row count in the report")
        let rests = first["rests"] as? Int ?? 0, restFrames = first["restFrames"] as? Int ?? 0
        var blank = 0, misplaced = 0, frames = 0
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        for (_, stats) in phases {
            blank += stats["blankFrames"] as? Int ?? 0
            misplaced += stats["misplacedFrames"] as? Int ?? 0
            frames += stats["frames"] as? Int ?? 0
        }
        print("STATUS_BAR_TAP rests=\(rests) restFrames=\(restFrames) frames=\(frames) blank=\(blank) misplaced=\(misplaced)")
        let numbers = XCTAttachment(string: "status-bar-tap rests=\(rests) restFrames=\(restFrames) frames=\(frames) blank=\(blank) misplaced=\(misplaced)\n")
        numbers.name = "status-bar-tap-numbers"
        numbers.lifetime = .keepAlways
        add(numbers)
        // Each tap took the page to the first row, and it rested there.
        XCTAssertEqual(rests, 3, "the page came to rest at the first row \(rests) times after 3 taps on the status bar")
        XCTAssertGreaterThan(restFrames, 90, "frames at rest at the first row")
        // And every frame on the way was drawn: none blank, none of other rows.
        for (key, stats) in phases {
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
        }
    }
}
