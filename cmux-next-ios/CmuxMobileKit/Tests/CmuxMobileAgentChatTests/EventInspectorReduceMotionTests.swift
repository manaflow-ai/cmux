#if os(iOS)
import SwiftUI
import Testing
@testable import CmuxMobileAgentChat

/// EVT-15 / SH-8: with Reduce Motion on, tapping the Event Inspector's "N new events" pill still
/// scrolled to the newest row with an animation (`withAnimation { proxy.scrollTo(...) }` with no
/// gate, gap audit B at a32235c8, ChatPolishScreens.swift:351; the last ungated iOS site
/// `reduce-motion-audit.py` counted). The jump now lands at once with Reduce Motion on and keeps
/// its animation otherwise.
@MainActor
@Suite struct EventInspectorReduceMotionTests {
    @Test func thePillsJumpLandsAtOnceWithReduceMotion() {
        #expect(EventInspectorList.jumpAnimation(reduceMotion: true) == nil,
                "the pill's jump animates with Reduce Motion on")
    }

    @Test func thePillsJumpStillMovesWithoutReduceMotion() {
        #expect(EventInspectorList.jumpAnimation(reduceMotion: false) != nil)
    }
}
#endif
