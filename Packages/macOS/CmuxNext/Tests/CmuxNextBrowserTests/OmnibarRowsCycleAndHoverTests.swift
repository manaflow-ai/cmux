import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// The omnibar's suggestion rows (Lucas 2026-11-14): Up and Down cycle through them endlessly, as Chrome's do.
@MainActor
struct OmnibarRowsCycleAndHoverTests {
    private let resolver = OmniboxResolver()

    private func reduce(_ inputs: [OmnibarInput], from state: OmnibarState) -> OmnibarState {
        inputs.reduce(state) { OmnibarReducer.reduce($0, $1, resolver: resolver).state }
    }

    /// An open card of three rows, the first highlighted by the keyboard.
    private func openCard() -> OmnibarState {
        var state = reduce([.focusGained(.keyboard), .fieldChanged(.init(text: "ab", selection: NSRange(location: 2, length: 0)), .insert)],
                           from: OmnibarState())
        state.popup.rows = (0..<3).map {
            BrowserSuggestion(kind: .search, title: "ab \($0)", detail: "", url: URL(string: "https://example.com/\($0)")!, score: 1)
        }
        state.popup.selected = 0
        state.popup.hover = nil
        state.popup.source = .keyboard
        return state
    }

    @Test func upFromTheFirstRowGoesToTheLast() {
        let state = openCard()
        #expect(state.isPopupOpen)
        #expect(reduce([.key(.up)], from: state).popup.highlighted == 2)
    }

    @Test func downFromTheLastRowGoesToTheFirst() {
        let state = reduce([.key(.down), .key(.down), .key(.down)], from: openCard())
        #expect(state.popup.highlighted == 0)
    }
}
