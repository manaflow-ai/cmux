#if os(iOS) && DEBUG
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// I36, 2026-12-04: with horizontal tabs the pages beside the one shown are live. A terminal page
/// beside an agent chat sees the chat's keyboard (its notifications are the window's), and as a page
/// that is not interactive it hid "its" keyboard: `window.endEditing(true)` from inside the page's
/// SwiftUI update ended the chat's editing, and the app hung on the spot (a spindump of the
/// simulator run: `EmbeddedTerminalControllerView.updateUIViewController` ->
/// `TerminalViewController.hideKeyboard()` spinning in UIKit). Hiding the keyboard now ends only
/// the page's own editing.
@MainActor
@Suite(.serialized) struct TerminalHideKeyboardScopeTests {
    @Test func anotherPagesFieldKeepsItsKeyboard() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        // The agent chat's composer: in the same window, outside the terminal's page.
        let chatField = UITextView(frame: CGRect(x: 0, y: 120, width: 200, height: 40))
        page.window.addSubview(chatField)
        #expect(chatField.becomeFirstResponder())
        page.screen.hideKeyboard()
        #expect(chatField.isFirstResponder, "the terminal page ended another page's editing")
    }

    @Test func theTerminalsOwnKeyboardStillHides() async throws {
        let page = try await TerminalTUIAreaTests.open(.embedded)
        defer { page.close() }
        page.screen.focusTerminal()
        try await TerminalPredictionInputTests.waitUntil(2) { page.screen.surface.isFirstResponder }
        try #require(page.screen.surface.isFirstResponder, "the terminal never took the keyboard")
        page.screen.hideKeyboard()
        #expect(!page.screen.surface.isFirstResponder, "the terminal kept its keyboard after Hide Keyboard")
    }
}
#endif
