import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor @Suite struct LayoutSublayerImplicitActionsTests {
    @Test func dockBackdropLayersDisableImplicitActions() {
        let view = DockBackdropView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
        for key in ["bounds", "position", "cornerRadius", "backgroundColor"] {
            #expect(view.fillLayer.actions?[key] is NSNull)
            #expect(view.fillLayer.action(forKey: key) == nil)
        }
        for key in ["bounds", "position", "path"] {
            #expect(view.rimMaskLayer.actions?[key] is NSNull)
            #expect(view.rimMaskLayer.action(forKey: key) == nil)
        }
    }

    @Test func stripScrollbarThumbDisablesImplicitActionsButPreservesOpacity() {
        let view = StripScrollbarView(hideClock: ContinuousClock())
        let thumb = view.thumbLayer
        for key in ["bounds", "position", "cornerRadius", "backgroundColor"] {
            #expect(thumb.actions?[key] is NSNull)
            #expect(thumb.action(forKey: key) == nil)
        }
        #expect(thumb.actions?["opacity"] == nil)
    }
}
