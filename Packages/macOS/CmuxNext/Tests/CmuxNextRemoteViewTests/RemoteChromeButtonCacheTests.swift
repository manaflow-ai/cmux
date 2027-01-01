import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteChromeButtonCacheTests {
    @Test func remoteChromeButtonCachesStyledTitleAndRestoresAfterTitleWrite() throws {
        _ = NSApplication.shared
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
        let expectedSecondary = try #require(
            RemoteChromeButton.ChannelKey(.secondaryLabelColor, appearance: button.effectiveAppearance)
        )
        #expect(button.cachedTitleKey?.text == expectedSecondary)
    }

    @Test func skipsRedundantAttributedTitleAndLayerFillWritesAndRestoresOverrides() {
        _ = NSApplication.shared
        let button = RemoteChromeButton(title: "Display", symbol: "display")

        var titleBuilds = 0
        var fillUpdates = 0
        button.makeAttributedTitle = { title, font, text in
            titleBuilds += 1
            return NSAttributedString(string: title, attributes: [.foregroundColor: text, .font: font])
        }
        button.onUpdateLayerFill = { fillUpdates += 1 }

        // First apply builds attributedTitle and sets layer background once.
        button.apply(text: .labelColor, hover: .systemGray, fill: .clear)
        #expect(titleBuilds == 1)
        #expect(fillUpdates == 1)

        // Repeated identical apply skips both attributedTitle rebuild and layer fill write.
        button.apply(text: .labelColor, hover: .systemGray, fill: .clear)
        #expect(titleBuilds == 1)
        #expect(fillUpdates == 1)

        // Changing resting fill updates layer fill without rebuilding attributedTitle.
        button.apply(text: .labelColor, hover: .systemGray, fill: .systemBlue)
        #expect(titleBuilds == 1)
        #expect(fillUpdates == 2)

        // Direct external contentTintColor override invalidates cache so re-applying restores tint and title.
        button.contentTintColor = .systemRed
        #expect(button.cachedTitleKey == nil)
        button.apply(text: .labelColor, hover: .systemGray, fill: .systemBlue)
        #expect(titleBuilds == 2)
        #expect(button.contentTintColor != .systemRed)

        // Direct external font override invalidates cache and rebuilds once.
        button.font = .systemFont(ofSize: 15, weight: .semibold)
        #expect(button.cachedTitleKey == nil)
        button.apply(text: .labelColor, hover: .systemGray, fill: .systemBlue)
        #expect(titleBuilds == 3)

        // Changing title invalidates cache and rebuilds once.
        button.title = "Audio"
        button.apply(text: .labelColor, hover: .systemGray, fill: .systemBlue)
        #expect(titleBuilds == 4)
        #expect(button.attributedTitle.string == "Audio")

        // Clearing layer resets appliedLayerFill so restoring a layer repaints the fill.
        button.wantsLayer = false
        button.updateLayer()
        #expect(fillUpdates == 2)
        button.wantsLayer = true
        button.updateLayer()
        #expect(fillUpdates == 3)
    }
}
