import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Typing "meaning" listed "meaning" first, the field's own text again with nothing that says what it does, and every
/// row in one weight (Lawrence 2026-12-07, "weird stuff in omnibar"). Chrome's omnibox: the what-you-typed search names
/// its engine ("meaning – Google Search"), a search suggestion draws what it adds to the typed words in bold
/// ("meaning**ful synonym**"), and a page row draws the typed words in bold in its title and address.
@MainActor
@Suite(.closesItsWindows)
struct OmnibarRowEmphasisTests {
    /// The search engine's suggest endpoint, answering every request with `words`.
    private struct Suggest: OmniboxSuggestFetching {
        let words: [String]
        func fetch(_ url: URL, ephemeral: Bool) async throws -> Data {
            try JSONSerialization.data(withJSONObject: ["q", words])
        }
    }

    /// One page the profile visited.
    private final class Pages: BrowserSuggestionProvider {
        let rows: [BrowserSuggestion]
        init(_ rows: [BrowserSuggestion]) { self.rows = rows }
        func suggestions(for text: String) async -> [BrowserSuggestion] { rows }
    }

    /// The rows of `text` as the card under a bar draws them.
    private func card(_ text: String, engine: OmniboxSuggestionEngine) async throws -> (labels: [NSAttributedString], window: NSWindow) {
        let rows = await engine.suggestions(for: text)
        let bar = AddressBarView(suggestionEngine: engine)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        bar.frame = NSRect(x: 10, y: 340, width: 600, height: 34)
        try #require(window.contentView).addSubview(bar)
        bar.showRows(rows, highlighted: 0)
        return (bar.panel.rowViews.map(\.label.attributedStringValue), window)
    }

    /// The text of `label` drawn heavier than its regular weight, run by run, trimmed ("" for none).
    private func bold(_ label: NSAttributedString) -> String {
        var runs: [String] = []
        label.enumerateAttribute(.font, in: NSRange(location: 0, length: label.length)) { value, range, _ in
            guard let font = value as? NSFont, NSFontManager.shared.weight(of: font) > 5 else { return }
            let run = (label.string as NSString).substring(with: range).trimmingCharacters(in: .whitespaces)
            if !run.isEmpty { runs.append(run) }
        }
        return runs.joined(separator: "|")
    }

    @Test func theTypedSearchNamesItsEngineAndSuggestionsBoldWhatTheyAdd() async throws {
        let engine = OmniboxSuggestionEngine()
        var remote = OmniboxRemoteConfiguration(fetcher: Suggest(words: ["meaning", "meaning of", "meaningful synonym", "the meaning of life", "define"]))
        remote.debounce = .zero
        engine.remote = remote
        let (labels, window) = try await card("meaning", engine: engine)
        defer { window.closeAfterTest() }
        #expect(labels.map(\.string) == ["meaning – Google Search", "meaning of", "meaningful synonym", "the meaning of life", "define"])
        // The typed text and its engine draw in one weight; each suggestion bolds what it adds, a word that does not
        // hold the typed text bolds whole.
        #expect(labels.map(bold) == ["", "of", "ful synonym", "the|of life", "define"])
    }

    @Test func aPageRowBoldsTheTypedWordsInItsTitleAndAddress() async throws {
        let page = BrowserSuggestion(kind: .history, title: "cmux: the terminal for agents", detail: "github.com/manaflow-ai/cmux",
                                     url: try #require(URL(string: "https://github.com/manaflow-ai/cmux")), score: 900)
        let engine = OmniboxSuggestionEngine(providers: [Pages([page])])
        let (labels, window) = try await card("cmux git", engine: engine)
        defer { window.closeAfterTest() }
        let row = try #require(labels.first { $0.string.hasPrefix("cmux: the") })
        #expect(row.string == "cmux: the terminal for agents – github.com")
        #expect(bold(row) == "cmux|git")
        // The what-you-typed search above it stays in one weight.
        #expect(labels.first.map(bold) == "")
        #expect(labels.first?.string == "cmux git – Google Search")
    }

    /// A typed address bolds the part of a page row's host it names, as Chrome bolds the typed prefix of a URL match.
    @Test func aTypedAddressBoldsTheHostItNames() async throws {
        let page = BrowserSuggestion(kind: .history, title: "manaflow-ai/cmux", detail: "github.com/manaflow-ai/cmux",
                                     url: try #require(URL(string: "https://github.com/manaflow-ai/cmux")), score: 900)
        let engine = OmniboxSuggestionEngine(providers: [Pages([page])])
        let (labels, window) = try await card("github.com/man", engine: engine)
        defer { window.closeAfterTest() }
        let row = try #require(labels.first { $0.string.hasPrefix("manaflow-ai/cmux") })
        #expect(row.string == "manaflow-ai/cmux – github.com")
        #expect(bold(row) == "github.com")
    }
}
