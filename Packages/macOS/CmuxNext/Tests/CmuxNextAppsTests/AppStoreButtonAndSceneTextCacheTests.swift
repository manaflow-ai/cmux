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

    @Test func sceneTextPreservesStrikethroughAcrossHelpUpdatesAndClearsWhenDisabled() throws {
        let initial = AppSceneNode(type: .text, props: [
            "text": .string("Ship Wave 41"),
            "strikethrough": .bool(true),
            "help": .string("Original help"),
        ])
        let view = AppSceneTextNSView(id: "t1", node: initial)
        view.configure(initial)
        let firstCache = try #require(view.cachedStrikethrough)
        #expect(firstCache.text == "Ship Wave 41")
        let initialStrike = view.label.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) as? Int
        #expect(initialStrike == NSUnderlineStyle.single.rawValue)

        let updatedHelp = AppSceneNode(type: .text, props: [
            "text": .string("Ship Wave 41"),
            "strikethrough": .bool(true),
            "help": .string("Updated help"),
        ])
        view.configure(updatedHelp)
        let afterHelpCache = try #require(view.cachedStrikethrough)
        #expect(afterHelpCache.text == "Ship Wave 41")
        let afterHelpStrike = view.label.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) as? Int
        #expect(afterHelpStrike == NSUnderlineStyle.single.rawValue)

        let plain = AppSceneNode(type: .text, props: [
            "text": .string("Ship Wave 41"),
            "strikethrough": .bool(false),
            "help": .string("Updated help"),
        ])
        view.configure(plain)
        #expect(view.cachedStrikethrough == nil)
        let plainStrike = view.label.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) as? Int
        #expect(plainStrike == nil)
    }
}
