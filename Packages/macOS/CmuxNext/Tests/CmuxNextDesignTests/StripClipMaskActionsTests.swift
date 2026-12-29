import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor @Suite struct StripClipMaskActionsTests {
    @Test func stripClipMaskAndHolesDisableImplicitActions() {
        let mask = StripClipMaskLayer()
        for key in ["bounds", "position", "backgroundColor"] {
            #expect(mask.actions?[key] is NSNull)
            #expect(mask.action(forKey: key) == nil)
        }
        mask.place(CGRect(x: 0, y: 0, width: 200, height: 100), cutouts: [CGRect(x: 10, y: 10, width: 40, height: 40)], scale: 2)
        let holes = mask.holes
        #expect(holes != nil)
        if let holes {
            for key in ["bounds", "position", "path", "contentsScale"] {
                #expect(holes.actions?[key] is NSNull)
                #expect(holes.action(forKey: key) == nil)
            }
        }
    }
}
