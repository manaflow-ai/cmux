import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite
struct MarqueeLabelCacheTests {
    @Test func layoutAndTextColorSkipRedundantWorkAcrossRepeatedPasses() {
        let label = MarqueeLabel(gate: Motion.sidebar, frame: NSRect(x: 0, y: 0, width: 120, height: 18))
        label.stringValue = "Long sidebar title that fades"
        label.textColor = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1)
        #expect(label.textColorApplyCount == 1)

        label.textColor = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1)
        #expect(label.textColorApplyCount == 1)

        label.layout()
        #expect(label.layoutApplyCount == 1)

        label.layout()
        label.layout()
        #expect(label.layoutApplyCount == 1)

        label.setTrailingOcclusion(24, animated: true)
        label.layout()
        #expect(label.layoutApplyCount == 2)

        label.layout()
        #expect(label.layoutApplyCount == 2)
    }
}
