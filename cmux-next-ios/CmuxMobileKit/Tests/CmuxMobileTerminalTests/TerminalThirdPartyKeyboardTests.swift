#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-21, on his iPhone: his keyboard is Wispr Flow. It came up in chats and in the
/// terminal's composer, but a tap on a terminal brought Apple's keyboard. The surface asked for
/// `.asciiCapable`, which iOS gives only to keyboards that declare `IsASCIICapable`.
///
/// A third-party keyboard is replaced for a secure field, a phone pad, an ASCII-only field or a
/// view with its own `inputView`. The terminal is none of these, and what such a keyboard
/// inserts goes to the program as typed.
@MainActor
@Suite struct TerminalThirdPartyKeyboardTests {
    private static func surface() -> TerminalSurfaceView {
        TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    }

    @Test func theTerminalTakesThePersonsKeyboard() {
        let surface = Self.surface()
        let traits: any UITextInputTraits = surface
        #expect(traits.keyboardType == .default)
        #expect((traits.isSecureTextEntry ?? false) == false)
        #expect((traits.textContentType ?? nil) == nil)
        #expect(surface.inputView == nil)
        #expect(surface.inputViewController == nil)
        // No keyboard of its own per terminal: iOS keeps the one last used everywhere.
        #expect(surface.textInputContextIdentifier == nil)
    }

    /// The surface and the composer ask for the same keyboard, so moving between them, or to a
    /// terminal not opened before, never changes it.
    @Test func theTerminalAsksForTheComposersKeyboard() {
        let traits: any UITextInputTraits = Self.surface()
        #expect(traits.keyboardType == ComposerUITextView().keyboardType)
    }

    /// Dictated or swiped text comes as one insert; an armed Ctrl still takes the next single key.
    @Test func aPhraseGoesAsTypedAndCtrlStillWorks() {
        var router = TerminalInputRouter()
        #expect(router.insertText("git status, please") == [.text("git status, please")])
        #expect(router.insertText("\u{E9}\u{65E5}") == [.text("\u{E9}\u{65E5}")])
        router.sticky.tap(.control, at: 100)
        let sent = router.insertText("c")
        guard case .key(let key)? = sent.first else {
            Issue.record("Ctrl and a letter is a key: \(sent)")
            return
        }
        #expect(key.mods == .control)
    }
}
#endif
