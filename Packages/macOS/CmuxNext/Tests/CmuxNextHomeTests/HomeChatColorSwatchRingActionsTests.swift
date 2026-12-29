import AppKit
@testable import CmuxNextHome
import QuartzCore
import Testing

@MainActor @Suite struct HomeChatColorSwatchRingActionsTests {
    @Test func selectionRingSuppressesImplicitLayerActions() {
        let swatch = HomeChatColorSwatch(color: nil, auto: false)
        swatch.layoutSubtreeIfNeeded()
        swatch.isSelected = true
        #expect(!swatch.ring.isHidden)
        for key in ["bounds", "position", "path", "strokeColor", "hidden"] {
            #expect(swatch.ring.action(forKey: key) is NSNull, "expected NSNull action for \(key)")
        }
    }
}
