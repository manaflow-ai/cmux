import AppKit
import Testing
@testable import MessagesLabHome

/// Share… in the MessagesLab Home chat pane anchors inside the chat host bounds with the right
/// vertical edge for its flipped coordinate system (manaflow-ai/cmux#77119 audit).
@Suite struct PaneMenuShareAnchorTests {
    @Test func visibleBubbleRectIsPreserved() {
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 700)
        let bubble = CGRect(x: 120, y: 240, width: 220, height: 48)
        #expect(ChatController.shareAnchorRect(for: bubble, in: bounds) == bubble)
    }

    @Test func partiallyScrolledBubbleClipsToHostBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 700)
        let scrolled = CGRect(x: 120, y: -30, width: 220, height: 80)
        #expect(ChatController.shareAnchorRect(for: scrolled, in: bounds)
                == CGRect(x: 120, y: 0, width: 220, height: 50))
    }

    @Test func offscreenOrZeroBubbleClampsToNonEmptyRectInsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 700)
        #expect(ChatController.shareAnchorRect(for: .zero, in: bounds)
                == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(ChatController.shareAnchorRect(for: CGRect(x: 600, y: 900, width: 50, height: 30), in: bounds)
                == CGRect(x: 419, y: 699, width: 1, height: 1))
        #expect(ChatController.shareAnchorRect(for: CGRect(x: 10, y: 10, width: 40, height: 20), in: .zero) == nil)
    }

    @Test func preferredEdgeOpensBelowBubbleForFlippedAndUnflippedHosts() {
        #expect(ChatController.sharePreferredEdge(isFlipped: true) == .maxY)
        #expect(ChatController.sharePreferredEdge(isFlipped: false) == .minY)
    }
}
