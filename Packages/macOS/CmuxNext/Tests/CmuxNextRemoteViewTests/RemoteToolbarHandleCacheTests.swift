import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite("RemoteToolbarHandle glyph size cache")
struct RemoteToolbarHandleCacheTests {
    @Test("reuses cached glyph intrinsic size across repeated layouts")
    func cachesGlyphSizeAcrossLayouts() throws {
        let handle = RemoteToolbarHandle()
        handle.layoutSubtreeIfNeeded()
        let first = try #require(handle.cachedGlyphSize)
        #expect(first.size.width > 0 && first.size.height > 0)

        handle.needsLayout = true
        handle.layoutSubtreeIfNeeded()
        let second = try #require(handle.cachedGlyphSize)
        #expect(second.scale == first.scale && second.size == first.size)
    }
}
