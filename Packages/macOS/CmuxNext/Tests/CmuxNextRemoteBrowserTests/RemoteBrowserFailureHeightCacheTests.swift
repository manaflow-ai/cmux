#if DEBUG
import AppKit
@testable import CmuxNextRemoteBrowser
import Testing

/// Verifies that ``RemoteBrowserContentView`` caches wrapped failure-label height across repeated layout
/// passes at the same width and clears the cache when the failure hides.
@MainActor @Suite struct RemoteBrowserFailureHeightCacheTests {
    @Test func cachesFailureHeightAndClearsWhenHidden() throws {
        let view = RemoteBrowserContentView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedFailureHeight == nil)

        view.showFailure("Remote browser session disconnected while loading this tab.")
        view.layoutSubtreeIfNeeded()
        let first = try #require(view.cachedFailureHeight)
        #expect(first.height > 0)

        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedFailureHeight?.key == first.key)
        #expect(view.cachedFailureHeight?.height == first.height)

        view.frame.size.width = 200
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let narrow = try #require(view.cachedFailureHeight)
        #expect(narrow.key.width != first.key.width)
        #expect(narrow.height >= first.height)

        view.showFailure(nil)
        #expect(view.cachedFailureHeight == nil)
    }
}
#endif
