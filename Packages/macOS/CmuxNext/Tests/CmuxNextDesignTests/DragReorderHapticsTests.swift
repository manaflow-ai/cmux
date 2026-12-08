import AppKit
@testable import CmuxNextDesign
import Testing

/// A drag-to-reorder taps the trackpad once each time the live drop slot moves (Arc's sidebar
/// tick): never on the drag's first slot, never while it stays, never twice for one move.
@MainActor
struct DragReorderHapticsTests {
    private final class Taps {
        var played: [NSHapticFeedbackManager.FeedbackPattern] = []
    }

    private func haptics<Slot: Hashable>(
        _ taps: Taps,
        pattern: @escaping DragReorderHaptics<Slot>.PatternFor = { _, _ in .alignment }
    ) -> DragReorderHaptics<Slot> {
        DragReorderHaptics(pattern: pattern) { taps.played.append($0) }
    }

    @Test func theFirstSlotOfADragIsQuiet() {
        let taps = Taps()
        var h: DragReorderHaptics<Int> = haptics(taps)
        #expect(h.update(3) == nil)
        #expect(taps.played.isEmpty, "the drag's start tapped")
    }

    @Test func eachMoveToANewSlotTapsOnce() {
        let taps = Taps()
        var h: DragReorderHaptics<Int> = haptics(taps)
        for slot in [3, 3, 4, 4, 4, 5, 4] {
            h.update(slot)
        }
        #expect(taps.played == [.alignment, .alignment, .alignment], "3→4, 4→5, 5→4: three taps")
    }

    @Test func leavingEveryTargetAndComingBackToTheSameSlotIsQuiet() {
        let taps = Taps()
        var h: DragReorderHaptics<Int> = haptics(taps)
        h.update(2)
        h.update(nil)
        h.update(2)
        #expect(taps.played.isEmpty)
        h.update(nil)
        h.update(5)
        #expect(taps.played == [.alignment], "a new slot after a gap still taps")
    }

    @Test func resetStartsTheNextDragQuiet() {
        let taps = Taps()
        var h: DragReorderHaptics<Int> = haptics(taps)
        #expect(h.isIdle)
        h.update(1)
        #expect(!h.isIdle)
        h.update(2)
        h.reset()
        #expect(h.isIdle)
        h.update(7)
        #expect(taps.played == [.alignment], "the second drag's first slot tapped")
    }

    @Test func thePatternFollowsTheCallersRule() {
        enum Slot: Hashable { case row(Int), intoGroup(String) }
        let taps = Taps()
        var h: DragReorderHaptics<Slot> = haptics(taps) { previous, next in
            switch (previous, next) {
            case (.row, .row): .alignment
            default: .levelChange
            }
        }
        h.update(.row(0))
        #expect(h.update(.row(1)) == .alignment)
        #expect(h.update(.intoGroup("a")) == .levelChange)
        #expect(h.update(.row(1)) == .levelChange)
        #expect(taps.played == [.alignment, .levelChange, .levelChange])
    }

    @Test func theBridgeNamesMapToTheTwoTaps() {
        #expect(NSHapticFeedbackManager.FeedbackPattern(dragReorderBridgeName: "alignment") == .alignment)
        #expect(NSHapticFeedbackManager.FeedbackPattern(dragReorderBridgeName: "levelChange") == .levelChange)
        #expect(NSHapticFeedbackManager.FeedbackPattern(dragReorderBridgeName: "bogus") == nil)
    }
}
