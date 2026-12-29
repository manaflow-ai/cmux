import AppKit
import QuartzCore
import Testing
@testable import CmuxNextBookmarks

@MainActor
@Suite("BookmarksBarView dropIndicator implicit actions")
struct BookmarksBarDropIndicatorActionsTests {
    @Test func dropIndicatorDisablesImplicitActions() {
        let bar = BookmarksBarView(frame: NSRect(x: 0, y: 0, width: 600, height: BookmarksBarView.height))
        for key in ["bounds", "position", "cornerRadius", "hidden", "backgroundColor"] {
            #expect(bar.dropLayer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(bar.dropLayer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
