@testable import CmuxNextSidebar
import Testing

/// A space swipe pages every event to its end (Lucas 2026-12-05: "it keeps getting stuck"): a pull out and back
/// brings the gesture's sum near zero, so the tracker stops reading it horizontal mid-swipe.
@Suite struct SpaceSwipeGateTests {
    @Test func aPullOutAndBackPagesToItsEnd() {
        var gate = SpaceSwipeGate()
        #expect(gate.feed(.began, horizontal: true) == .began)
        #expect(gate.feed(.changed, horizontal: true) == .changed)
        #expect(gate.feed(.changed, horizontal: false) == .changed)
        #expect(gate.feed(.ended, horizontal: false) == .ended)
        #expect(gate.feed(.momentum, horizontal: false) == nil)
        #expect(!gate.paging)
    }

    @Test func aGestureStartsPagingWhenItTurnsHorizontal() {
        var gate = SpaceSwipeGate()
        #expect(gate.feed(.began, horizontal: false) == nil)
        #expect(gate.feed(.changed, horizontal: true) == .began)
        #expect(gate.feed(.changed, horizontal: false) == .changed)
    }

    @Test func aGestureThatNeverPagesEndsWithNothing() {
        var gate = SpaceSwipeGate()
        #expect(gate.feed(.began, horizontal: false) == nil)
        #expect(gate.feed(.changed, horizontal: false) == nil)
        #expect(gate.feed(.ended, horizontal: false) == nil)
    }

    @Test func aNewGestureStartsAgain() {
        var gate = SpaceSwipeGate()
        _ = gate.feed(.began, horizontal: true)
        #expect(gate.feed(.began, horizontal: false) == nil)
        #expect(!gate.paging)
    }
}
