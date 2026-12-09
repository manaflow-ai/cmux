import Foundation
import Testing
@testable import CmuxMobileSupport

/// `ComposerSendMotion` (T18, Aziz 2026-12-04: "a nice but subtle transition just like the ChatGPT
/// app does"): every composer's send button grows in a little and fades, briefly and without
/// bounce, and only fades with Reduce Motion on.
struct ComposerSendMotionTests {
    @Test func theSendButtonGrowsInFromALittleSmallerAndFades() {
        let motion = ComposerSendMotion(reduceMotion: false)
        // Subtle: smaller, but still the button (not a pop from nothing).
        #expect(motion.hiddenScale >= 0.6)
        #expect(motion.hiddenScale < 1)
        #expect(motion.hiddenOpacity == 0)
    }

    @Test func itIsQuickAndNeverOvershoots() {
        let motion = ComposerSendMotion(reduceMotion: false)
        #expect(motion.duration >= 0.2)
        #expect(motion.duration <= 0.3)
        // No bounce: the button never grows past its size and settles back.
        #expect(motion.bounce == 0)
    }

    @Test func reduceMotionOnlyFades() {
        let motion = ComposerSendMotion(reduceMotion: true)
        // HIG Accessibility: with Reduce Motion, no zooming or scaling; a fade in its place.
        #expect(motion.hiddenScale == 1)
        #expect(motion.hiddenOpacity == 0)
        #expect(motion.duration > 0)
        #expect(motion.duration <= 0.3)
        #expect(motion.bounce == 0)
    }
}
