import AppKit
@testable import CmuxNextBrowser
import Testing

/// A pane's own address field (a chat's or a terminal's, ``NewTabOmnibarRow/paneField``) opens its address in another
/// tab, and no page ever reports to it.
@MainActor @Suite(.serialized) struct PaneOwnFieldCommitTests {
    static func field(open: @escaping @MainActor (URL) -> Void) -> NewTabOmnibarRow {
        NewTabOmnibarRow.paneField(key: "t1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, open: open, focusPage: {})
    }

    static func type(_ text: String, in bar: AddressBarView) {
        bar.controller.send(.focusGained(.keyboard))
        var current = ""
        for character in text {
            current.append(character)
            bar.controller.send(.fieldChanged(.init(text: current, selection: NSRange(location: current.utf16.count, length: 0)), .insert))
        }
    }

    /// The address stayed as the field's page: the field showed it as its text, with a site's chip where the
    /// search glyph is (Lucas 2026-12-05: "the URL gets stuck", "the search icon is missing").
    @Test(arguments: [OmnibarInput.Disposition.currentTab, .newForegroundTab])
    func theFieldShowsNoAddressAfterItOpensOne(disposition: OmnibarInput.Disposition) throws {
        var opened: [URL] = []
        let row = Self.field { opened.append($0) }
        let bar = row.chrome.addressBar
        Self.type("example.com", in: bar)
        bar.controller.send(.key(.enter(disposition)))
        #expect(opened.map(\.host) == ["example.com"], "the address opens once")
        let state = bar.controller.state
        #expect(state.pageURL == nil, "the field has no page")
        #expect(state.displayText.isEmpty && state.fieldText.isEmpty, "the field shows its placeholder")
        #expect(bar.chip.indicator.symbol == PageInfoIndicator.searchSymbol, "the search glyph, not a site's chip")
    }

    /// A second address typed after the first opens too, from an empty field.
    @Test func theFieldOpensAgainAfterACommit() throws {
        var opened: [URL] = []
        let row = Self.field { opened.append($0) }
        let bar = row.chrome.addressBar
        Self.type("example.com", in: bar)
        bar.controller.send(.key(.enter(.currentTab)))
        Self.type("example.org", in: bar)
        bar.controller.send(.key(.enter(.currentTab)))
        #expect(opened.map(\.host) == ["example.com", "example.org"])
        #expect(bar.controller.state.pageURL == nil)
    }
}
