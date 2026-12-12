import XCTest

/// Throwaway probe, not for merge: the Workspaces scroll indicator (WorkspacesScrollKnob) under a finger,
/// recorded for a visual diff of manaflow-ai/cmux#81600 against NIGHTLY. Run with `test ui=KnobVisualDiffUITests video`.
/// Same list rig and launch as WorkspacesParityUITests (UIStateCaptureCase).
final class KnobVisualDiffUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor
    func testKnobHeldAndReleased() {
        let env = WorkspacesParityUITests.rig(count: 24)
        capture([
            Scene(group: "knob-vdiff", id: "held", args: WorkspacesParityUITests.list, env: env, settle: 1) { app in
                C.steps([{ WorkspacesParityUITests.rows(app) }, { WorkspacesParityUITests.rest(app) }, {
                    let list = WorkspacesParityUITests.listView(app)
                    let w = list.frame.width, h = list.frame.height
                    let origin = list.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
                    for attempt in 0..<3 {
                        // A short held drag of the list shows the indicator near the top of its track.
                        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                            .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50)),
                                   withVelocity: .slow, thenHoldForDuration: 0)
                        // A finger on the indicator: held (it widens), dragged down the track, held, lifted.
                        let knob = origin.withOffset(CGVector(dx: w - 9, dy: h * (0.26 + 0.04 * Double(attempt))))
                        knob.press(forDuration: 0.6, thenDragTo: knob.withOffset(CGVector(dx: 0, dy: 160)),
                                   withVelocity: 120, thenHoldForDuration: 1.5)
                        self.shot(app, "knob-\(attempt + 1)-released")
                        C.pause(2)
                        list.swipeDown(velocity: .fast)
                        list.swipeDown(velocity: .fast)
                        C.pause(2)
                    }
                    return nil
                }])
            },
        ])
    }
}
