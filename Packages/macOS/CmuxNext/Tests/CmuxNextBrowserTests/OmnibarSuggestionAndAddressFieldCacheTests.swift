import AppKit
import CmuxNextIcons
@testable import CmuxNextBrowser
import Testing

/// Caches kind icons and attributed text across repeat theme/appearance/write updates on
/// ``SuggestionRowView`` and ``AddressField``.
@MainActor @Suite struct OmnibarSuggestionAndAddressFieldCacheTests {
    @Test func suggestionRowCachesKindIconsAndPreservesTextAcrossRepeatAppearanceUpdates() throws {
        let url = try #require(URL(string: "https://example.com/docs"))
        let search = BrowserSuggestion(kind: .search, title: "cmux", detail: "Google Search", url: url, score: 1)
        let history = BrowserSuggestion(kind: .history, title: "Docs", detail: "example.com", url: url, score: 1)
        let row = SuggestionRowView(suggestion: search)
        var resolvedKinds: [IconName] = []
        row.resolveKindIcon = { kind, side in
            resolvedKinds.append(kind)
            return NSImage(size: NSSize(width: side, height: side))
        }

        row.show(history)
        row.show(search)
        row.show(history)
        row.show(search)
        #expect(resolvedKinds == [.history, .browserOmniboxSearch])

        let first = row.label.attributedStringValue
        row.viewDidChangeEffectiveAppearance()
        #expect(row.label.attributedStringValue.isEqual(to: first))
    }

    @Test func addressFieldPreservesAttributedTextAcrossRepeatWriteAndAppearanceUpdates() throws {
        let field = AddressField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        let url = try #require(URL(string: "https://example.com/path/to/page"))
        field.write("example.com/path/to/page", style: .compactURL(url))
        let first = field.attributedStringValue
        #expect(first.string == "example.com/path/to/page")

        field.write("example.com/path/to/page", style: .compactURL(url))
        field.viewDidChangeEffectiveAppearance()
        #expect(field.attributedStringValue.isEqual(to: first))

        field.write("other.dev", style: .plain)
        #expect(field.attributedStringValue.string == "other.dev")
    }
}
