import XCTest

/// A drag that starts just under the Chief header scrolls the transcript (FlowSuite
/// `chief-drag-under-header-scrolls`). Under the navigation bar the Chief screen keeps since
/// 2026-12-10, the host of Chief's bar (a failed turn, the Mac away) took the bar's own top safe
/// area as its height while it showed nothing: an empty strip 116 pt tall under the header (on an
/// iPhone 17 Pro) took every touch that began in it, and the transcript started 124 pt lower.
final class ChiefDragUnderHeaderUITests: ChiefBenchCase {
    @MainActor
    func testADragFromUnderTheHeaderScrollsTheTranscript() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000)
        send("open")
        pause(2.5)
        shot("chief-under-header")
        let opened = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(opened["pinned"] as? Bool, true, "Chief opens on its newest message (state \(opened))")
        let room = try XCTUnwrap(opened["headerRoom"] as? Double, "the room under the header (state \(opened))")
        XCTAssertEqual(room, 0, "no bar shows under the header, yet the transcript keeps \(room) pt of room for one")
        let header = try XCTUnwrap(opened["headerBottom"] as? Double, "the header's bottom edge (state \(opened))")
        let middle = app.frame.width / 2
        // From 12 pt under the header down past where the empty strip ended.
        for below in stride(from: 12.0, through: 162.0, by: 30.0) {
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: middle, dy: header + below))
            let end = start.withOffset(CGVector(dx: 0, dy: 260))
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
            pause(1.2)
            send("wait", ["ms": 10])
            let after = try XCTUnwrap(state(), "the runner's state")
            XCTAssertEqual(after["pinned"] as? Bool, false,
                           "a drag down that began \(Int(below)) pt under the header did not scroll the transcript")
            send("bottom")
            pause(1)
        }
    }
}
