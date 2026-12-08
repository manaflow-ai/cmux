import AppKit
@testable import CmuxNextBrowser
import Testing

/// A pane's own address field (a chat's or a terminal's, ``NewTabOmnibarRow/paneField``) opens its address in another
/// tab, and no page ever reports to it.
@MainActor @Suite(.serialized) struct PaneOwnFieldCommitTests {
    static func field(open: @escaping @MainActor (URL, OmnibarDisposition) -> Void) -> NewTabOmnibarRow {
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
    @Test(arguments: [OmnibarInput.Disposition.currentTab, .newForegroundTab, .newWindow])
    func theFieldShowsNoAddressAfterItOpensOne(disposition: OmnibarInput.Disposition) throws {
        var opened: [(URL, OmnibarDisposition)] = []
        let row = Self.field { opened.append(($0, $1)) }
        let bar = row.chrome.addressBar
        Self.type("example.com", in: bar)
        bar.controller.send(.key(.enter(disposition)))
        #expect(opened.map(\.0.host) == ["example.com"], "the address opens once")
        let expected: OmnibarDisposition = switch disposition {
        case .currentTab: .currentTab
        case .newForegroundTab: .newForegroundTab
        case .newBackgroundTab: .newBackgroundTab
        case .newWindow: .newWindow
        }
        #expect(opened.map(\.1) == [expected], "the exact disposition is preserved")
        let state = bar.controller.state
        #expect(state.pageURL == nil, "the field has no page")
        #expect(state.displayText.isEmpty && state.fieldText.isEmpty, "the field shows its placeholder")
        #expect(bar.chip.indicator.symbol == PageInfoIndicator.searchSymbol, "the search glyph, not a site's chip")
    }

    /// Cmd-Return / Option-Shift-Return in a compact pane field opens in the background and keeps the editing session.
    @Test func backgroundCommitKeepsTypedTextAndPassesBackgroundDisposition() throws {
        var opened: [(URL, OmnibarDisposition)] = []
        let row = Self.field { opened.append(($0, $1)) }
        let bar = row.chrome.addressBar
        Self.type("example.com", in: bar)
        bar.controller.send(.key(.enter(.newBackgroundTab)))
        #expect(opened.map(\.0.host) == ["example.com"])
        #expect(opened.map(\.1) == [.newBackgroundTab])
        #expect(bar.controller.state.isEditing, "background open keeps editing active")
        #expect(bar.controller.state.fieldText == "example.com", "background open keeps typed text")
    }

    /// NewTabOmnibarRow forwards every disposition verbatim and keeps the editing session open on `.newBackgroundTab`.
    @Test func newTabOmnibarRowPreservesDispositionsAndKeepsSessionOnBackgroundOpen() throws {
        var opened: [(URL, OmnibarDisposition)] = []
        let actions = NewTabOmnibarRow.Actions(open: { opened.append(($0, $1)) }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let row = NewTabOmnibarRow(key: "nt1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        let bar = row.chrome.addressBar

        Self.type("hello world", in: bar)
        bar.controller.send(.key(.enter(.newBackgroundTab)))
        #expect(opened.count == 1 && opened[0].1 == .newBackgroundTab)
        #expect(bar.controller.state.isEditing && bar.controller.state.fieldText == "hello world")

        bar.controller.send(.key(.enter(.newForegroundTab)))
        #expect(opened.count == 2 && opened[1].1 == .newForegroundTab)
        #expect(!bar.controller.state.isEditing)

        Self.type("example.org", in: bar)
        bar.controller.send(.key(.enter(.newWindow)))
        #expect(opened.count == 3 && opened[2].1 == .newWindow)

        Self.type("example.net", in: bar)
        bar.controller.send(.key(.enter(.currentTab)))
        #expect(opened.count == 4 && opened[3].1 == .currentTab)
    }

    /// A second address typed after the first opens too, from an empty field.
    @Test func theFieldOpensAgainAfterACommit() throws {
        var opened: [URL] = []
        let row = Self.field { url, _ in opened.append(url) }
        let bar = row.chrome.addressBar
        Self.type("example.com", in: bar)
        bar.controller.send(.key(.enter(.currentTab)))
        Self.type("example.org", in: bar)
        bar.controller.send(.key(.enter(.currentTab)))
        #expect(opened.map(\.host) == ["example.com", "example.org"])
        #expect(bar.controller.state.pageURL == nil)
    }
}
