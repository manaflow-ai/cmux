import XCTest

/// Throwaway probe, not for merge: the Workspaces scroll indicator (WorkspacesScrollKnob) under a finger,
/// recorded for a visual diff of manaflow-ai/cmux#81600 against NIGHTLY. Run with `test ui=KnobVisualDiffUITests video`.
final class KnobVisualDiffUITests: XCTestCase {
    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor
    func testKnobHeldAndReleased() {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-tab", "workspaces"]
        app.launchEnvironment.merge([
            "CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_COUNT": "24",
            "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0",
        ]) { $1 }
        app.launch()
        let list = app.descendants(matching: .any)["workspaces.list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 60), "no workspaces.list")
        sleep(3)
        shot(app, "knob-0-rest")
        let w = list.frame.width, h = list.frame.height
        let origin = list.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        for attempt in 0..<3 {
            // A short held drag of the list shows the indicator near the top of its track.
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50)),
                       withVelocity: .slow, thenHoldForDuration: 0)
            // A finger on the indicator: held (it widens), dragged down the track, held, lifted (it settles back).
            let knob = origin.withOffset(CGVector(dx: w - 9, dy: h * (0.26 + 0.04 * Double(attempt))))
            knob.press(forDuration: 0.6, thenDragTo: knob.withOffset(CGVector(dx: 0, dy: 160)),
                       withVelocity: 120, thenHoldForDuration: 1.5)
            shot(app, "knob-\(attempt + 1)-released")
            sleep(2)
            // Back to the top for the next try.
            list.swipeDown(velocity: .fast)
            list.swipeDown(velocity: .fast)
            sleep(2)
        }
    }
}
