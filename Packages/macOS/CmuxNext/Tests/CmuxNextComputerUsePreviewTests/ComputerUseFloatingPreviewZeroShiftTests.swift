import AppKit
@testable import CmuxNextComputerUsePreview
import QuartzCore
import Testing

@MainActor
struct ComputerUseFloatingPreviewZeroShiftTests {
    @Test func frameAndPointerLayersDisableImplicitCoreAnimationActions() throws {
        let view = ComputerUseFloatingPreviewView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let frameLayer = try #require(view.layer?.sublayers?.first)
        let pointerLayer = try #require(frameLayer.sublayers?.first)

        for key in ["bounds", "position", "contents", "hidden"] {
            #expect(frameLayer.action(forKey: key) is NSNull, "frameLayer should disable implicit action for \(key)")
        }
        for key in ["bounds", "position", "hidden", "borderColor"] {
            #expect(pointerLayer.action(forKey: key) is NSNull, "pointerLayer should disable implicit action for \(key)")
        }

        view.show(nil)
        #expect(frameLayer.animationKeys() ?? [] == [])
        #expect(pointerLayer.animationKeys() ?? [] == [])
    }
}
