import XCTest

/// Throwaway probe, not for merge: the Workspaces scroll indicator (WorkspacesScrollKnob) under a finger,
/// recorded for a visual diff of manaflow-ai/cmux#81600 against NIGHTLY. Run with `test ui=KnobVisualDiffUITests video`.
/// Same list rig and launch as WorkspacesParityUITests (UIStateCaptureCase). The probe branches give the knob the
/// accessibility identifier `workspaces.knob.probe` and keep it on screen after the list rests
/// (`CMUX_KNOB_PROBE_REST`), the same on both sides, so the test finds it as an element and presses its center.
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
        var env = WorkspacesParityUITests.rig(count: 24)
        env["CMUX_KNOB_PROBE_REST"] = "600"
        capture([
            Scene(group: "knob-vdiff", id: "held", args: WorkspacesParityUITests.list, env: env, settle: 1) { app in
                C.steps([{ WorkspacesParityUITests.rows(app) }, { WorkspacesParityUITests.rest(app) }, {
                    let list = WorkspacesParityUITests.listView(app)
                    // A short drag of the list shows the indicator; the probe keeps it shown.
                    list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                        .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50)),
                               withVelocity: .slow, thenHoldForDuration: 0)
                    let knob = app.descendants(matching: .any)["workspaces.knob.probe"]
                    let deadline = Date().addingTimeInterval(8)
                    while !(knob.exists && knob.isHittable) && Date() < deadline { C.pause(0.2) }
                    guard knob.exists, knob.isHittable else { return "no hittable workspaces.knob.probe" }
                    self.shot(app, "knob-shown frame=\(knob.frame)")
                    // A finger on the indicator: held (it widens), dragged down the track, held, lifted.
                    let center = knob.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    center.press(forDuration: 0.6, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 160)),
                                 withVelocity: 120, thenHoldForDuration: 1.5)
                    self.shot(app, "knob-released frame=\(knob.exists ? "\(knob.frame)" : "gone")")
                    C.pause(1)
                    list.swipeDown(velocity: .fast)
                    list.swipeDown(velocity: .fast)
                    C.pause(1)
                    return nil
                }])
            },
        ])
    }
}
