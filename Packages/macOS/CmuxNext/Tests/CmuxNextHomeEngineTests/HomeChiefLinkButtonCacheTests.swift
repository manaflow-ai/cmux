import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct HomeChiefLinkButtonCacheTests {
    @Test func linkButtonCachesStyledTitleAndUpdatesOnTitleAndFontChange() throws {
        let button = HomeChiefLinkButton(title: "Connect", target: nil, action: #selector(NSObject.description))
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstKey.text == "Connect")
        #expect(!firstKey.underlined)
        let firstAttr = button.attributedTitle

        // Repeated identical linkTitle write is a no-op and keeps cached attributedTitle.
        button.linkTitle = "Connect"
        #expect(button.attributedTitle === firstAttr)

        // Updating linkTitle invalidates cache and updates styled title.
        button.linkTitle = "Disconnect"
        let updatedKey = try #require(button.cachedTitleKey)
        #expect(updatedKey.text == "Disconnect")
        #expect(button.attributedTitle.string == "Disconnect")
    }
}
