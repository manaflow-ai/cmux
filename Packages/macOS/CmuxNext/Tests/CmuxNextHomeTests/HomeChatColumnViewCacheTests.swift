import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChatColumnViewCacheTests {
    @Test func cachesButtonPlacementAcrossSteadyLayoutsAndInvalidatesOnHeightChange() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        let compose = HomeChatComposeButton(label: "New message")
        let column = HomeChatColumnView(content: content, compose: compose)

        var placements = 0
        column.onPlaceButtons = { placements += 1 }

        column.layout()
        #expect(placements == 1)

        // Repeat layout at identical height and controls skips frame writes.
        column.layout()
        #expect(placements == 1)

        // Width-only change does not move top-left buttons.
        column.frame = NSRect(x: 0, y: 0, width: 560, height: 600)
        column.layout()
        #expect(placements == 1)

        // Height change invalidates PlacementKey once.
        column.frame = NSRect(x: 0, y: 0, width: 560, height: 680)
        column.layout()
        column.layout()
        #expect(placements == 2)
    }
}
