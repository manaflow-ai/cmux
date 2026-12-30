import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenToolbarWidthCacheTests {
    @Test func cachedRawTextWidthMatchesUncachedAndReusesInstanceCache() {
        let model = MacScreenPaneModel(session: nil, name: "Screen", gate: .open)
        let toolbar = MacScreenToolbarView(model: model, actions: MacScreenChromeActions())
        let font = MacScreenType.body
        let sample = "View Only · 888 ms"
        let expected = NSAttributedString(string: sample, attributes: [.font: font]).size().width
        let first = toolbar.cachedRawTextWidth(sample, font: font)
        let countAfterFirst = toolbar.cachedTextWidths.count
        let second = toolbar.cachedRawTextWidth(sample, font: font)
        #expect(first == expected)
        #expect(second == first)
        #expect(toolbar.cachedTextWidths.count == countAfterFirst)
    }
}
