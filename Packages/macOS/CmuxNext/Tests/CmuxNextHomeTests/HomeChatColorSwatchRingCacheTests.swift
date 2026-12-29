import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChatColorSwatchRingCacheTests {
    @Test func unselectedSwatchDefersRingLayerUntilSelected() {
        let swatch = HomeChatColorSwatch(color: nil, auto: false)
        swatch.frame = NSRect(x: 0, y: 0, width: HomeChatColorSwatch.size, height: HomeChatColorSwatch.size)
        swatch.layoutSubtreeIfNeeded()
        #expect(!swatch.ringLayerBuilt)

        swatch.isSelected = true
        swatch.layoutSubtreeIfNeeded()
        #expect(swatch.ringLayerBuilt)
    }
}
