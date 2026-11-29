#if os(iOS)
import CmuxMobileDesign
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Leo, 2026-11-29: "THE TERMINAL THING" / "THE TYPING THE BEHAVIOUR ETC".
/// A letter the software keyboard types must not make it read the terminal's
/// document again (#47129: about 11 ms of main thread a key while an agent
/// streams), and the terminal's input views stay raw: no autocorrect,
/// predictions, smart punctuation, capitals, AutoFill or Writing Tools.
@MainActor
@Suite struct TerminalKeyboardRereadTests {
    /// Counts the keyboard's re-reads: each textWillChange/textDidChange pair
    /// makes UIKit ask the input view for its document and caret again.
    final class CountingDelegate: NSObject, UITextInputDelegate {
        var textChanges = 0
        var selectionChanges = 0
        func selectionWillChange(_ textInput: (any UITextInput)?) {}
        func selectionDidChange(_ textInput: (any UITextInput)?) { selectionChanges += 1 }
        func textWillChange(_ textInput: (any UITextInput)?) {}
        func textDidChange(_ textInput: (any UITextInput)?) { textChanges += 1 }
        // Required by the iOS 27 SDK (iOS 18.4+): Messages-style conversation context.
        func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
    }

    @Test func lettersTypedInARowAreNotReannounced() {
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let delegate = CountingDelegate()
        surface.inputDelegate = delegate
        // The first key after input the keyboard did not type re-announces once.
        surface.insertText("l")
        let afterFirst = delegate.textChanges
        #expect(afterFirst <= 1)
        for letter in "s-la" { surface.insertText(String(letter)) }
        #expect(delegate.textChanges == afterFirst, "re-reads per letter: \(delegate.textChanges - afterFirst) over 4 keys")
        #expect(delegate.selectionChanges == 0)
        // A space returns the context to the anchor (no ". " shortcut): one re-read.
        surface.insertText(" ")
        #expect(delegate.textChanges == afterFirst + 1)
        surface.insertText("x")
        #expect(delegate.textChanges == afterFirst + 1)
    }

    @Test func terminalSurfaceTraitsStayRaw() {
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        #expect(surface.autocorrectionType == .no)
        #expect(surface.spellCheckingType == .no)
        #expect(surface.autocapitalizationType == UITextAutocapitalizationType.none)
        #expect(surface.smartQuotesType == .no)
        #expect(surface.smartDashesType == .no)
        #expect(surface.smartInsertDeleteType == .no)
        #expect(surface.inlinePredictionType == .no)
        #expect(surface.keyboardType == .asciiCapable)
        #expect(surface.textContentType == nil)
        #expect(surface.writingToolsBehavior == UIWritingToolsBehavior.none)
        #expect(surface.allowedWritingToolsResultOptions.isEmpty)
    }

    /// The terminal composer with its Autocorrect toggle off (the default).
    @Test func terminalComposerTraitsStayRawByDefault() {
        let view = UITextView()
        ComposerTextView.applyAutocorrect(false, to: view)
        #expect(view.autocorrectionType == .no)
        #expect(view.spellCheckingType == .no)
        #expect(view.inlinePredictionType == .no)
    }
}
#endif
