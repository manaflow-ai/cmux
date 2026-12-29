import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteChromeButtonCacheTests {
    @Test func remoteChromeButtonCachesStyledTitleAndRestoresAfterTitleWrite() throws {
        let button = RemoteChromeButton(title: "Reconnect")
        button.apply(text: .labelColor, hover: .selectedContentBackgroundColor)
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstKey.title == "Reconnect")
        let firstAttr = button.attributedTitle

        // Repeated apply with identical parameters reuses the attributed title.
        button.apply(text: .labelColor, hover: .selectedContentBackgroundColor)
        #expect(button.attributedTitle === firstAttr)

        // Writing plain title clears the cache even when the string matches, so apply restores attributes.
        button.title = "Reconnect"
        #expect(button.cachedTitleKey == nil)
        button.apply(text: .secondaryLabelColor, hover: .selectedContentBackgroundColor)
        #expect(button.cachedTitleKey?.title == "Reconnect")
        #expect(button.cachedTitleKey?.text == .secondaryLabelColor)
    }
}
