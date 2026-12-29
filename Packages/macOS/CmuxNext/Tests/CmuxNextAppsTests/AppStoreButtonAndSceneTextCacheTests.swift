import AppKit
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppStoreButtonAndSceneTextCacheTests {
    @Test func appStoreButtonCachesIntrinsicWidthAcrossLayoutQueries() throws {
        let button = AppStoreButton("Install", style: .primary) {}
        let first = button.intrinsicContentSize
        let cached = try #require(button.cachedIntrinsicWidth)
        #expect(cached.width == first.width)
        #expect(button.intrinsicContentSize == first)

        button.isEnabled = false
        #expect(button.cachedIntrinsicWidth == nil)
        let disabledSize = button.intrinsicContentSize
        #expect(button.cachedIntrinsicWidth?.width == disabledSize.width)
    }
}
