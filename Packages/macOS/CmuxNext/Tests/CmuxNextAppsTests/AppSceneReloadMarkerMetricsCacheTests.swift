import AppKit
@testable import CmuxNextApps
import Testing

/// Verifies that ``AppSceneReloadMarkerView`` shares cached label size across ``height`` and ``layout()``.
@MainActor @Suite struct AppSceneReloadMarkerMetricsCacheTests {
    @Test func sharesCachedLabelSizeAcrossHeightAndLayout() throws {
        let marker = AppSceneReloadMarkerView(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        marker.show("SyntaxError: unexpected token at app.py:12")

        let height = marker.height
        let first = try #require(marker.cachedLabelSize)
        #expect(height > 0)
        #expect(first.size.width > 0)

        marker.frame = NSRect(x: 0, y: 0, width: 240, height: height)
        marker.layoutSubtreeIfNeeded()
        #expect(marker.cachedLabelSize?.key == first.key)
        #expect(marker.cachedLabelSize?.size == first.size)
    }
}
