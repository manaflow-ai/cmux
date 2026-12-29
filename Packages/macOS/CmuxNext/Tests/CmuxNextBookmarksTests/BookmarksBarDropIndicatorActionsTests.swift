import AppKit
@testable import CmuxNextBookmarks
import QuartzCore
import Testing

@MainActor @Suite struct BookmarksBarDropIndicatorActionsTests {
    @Test func dropIndicatorSuppressesImplicitLayerActions() {
        let bar = BookmarksBarView(frame: NSRect(x: 0, y: 0, width: 320, height: BookmarksBarView.height))
        for key in ["bounds", "position", "cornerRadius", "hidden", "backgroundColor"] {
            #expect(bar.dropLayer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(bar.dropLayer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
