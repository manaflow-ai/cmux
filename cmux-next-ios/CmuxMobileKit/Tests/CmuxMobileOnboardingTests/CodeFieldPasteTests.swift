#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileDesign
@testable import CmuxMobileOnboarding

/// Aziz, 2026-12-05: "we should enable pasting in the email code in login for ios". The
/// code boxes drew over a 1 x 1 SwiftUI field, so a hold on them showed no Paste. The field
/// under the boxes (``CodeFieldView``) now offers Paste, and only Paste, in its edit menu;
/// the menu's Paste, Command-V and VoiceOver's Edit rotor all call its `paste(_:)`. Each
/// test reads a pasteboard of its own, never the general one.
@MainActor
@Suite struct CodeFieldPasteTests {
    private static let paste = #selector(UIResponderStandardEditActions.paste(_:))

    private func pasteboard(_ string: String?) throws -> UIPasteboard {
        let board = try #require(UIPasteboard(name: UIPasteboard.Name("cmux.test.codePaste.\(UUID().uuidString)"), create: true))
        if let string { board.string = string }
        return board
    }

    private func field(length: Int = 6, pasting string: String?) throws -> CodeFieldView {
        let view = CodeFieldView(characters: .alphanumeric, length: length)
        view.field.pasteboard = try pasteboard(string)
        return view
    }

    @Test func theEditMenuOffersPasteAndNothingElse() throws {
        let view = try field(pasting: "Your code is fwt-88n")
        #expect(view.field.canPerformAction(Self.paste, withSender: nil))
        let others = [
            #selector(UIResponderStandardEditActions.copy(_:)),
            #selector(UIResponderStandardEditActions.cut(_:)),
            #selector(UIResponderStandardEditActions.select(_:)),
            #selector(UIResponderStandardEditActions.selectAll(_:)),
            #selector(UIResponderStandardEditActions.delete(_:)),
        ]
        for action in others {
            #expect(!view.field.canPerformAction(action, withSender: nil), "\(action)")
        }
    }

    @Test func noPasteWithNothingToPaste() throws {
        let view = try field(pasting: nil)
        #expect(!view.field.canPerformAction(Self.paste, withSender: nil))
    }

    /// The email's line, copied whole: the boxes fill with the code, the binding hears it
    /// once, and the code is complete, so the step verifies at once.
    @Test func pasteFillsTheEmailCodeAndCompletesIt() throws {
        let view = try field(pasting: "Your code is fwt-88n")
        var heard: [String] = []
        view.onChange = { heard.append($0) }
        view.field.paste(nil)
        #expect(view.code == "FWT88N")
        #expect(view.field.text == "FWT88N")
        #expect(heard == ["FWT88N"])
        #expect(EmailCodeEntry().isComplete(view.code))
    }

    /// A whole pasted code replaces what was typed; a part goes after it.
    @Test func pasteAfterTyping() throws {
        let view = try field(pasting: "FWT88N")
        view.show("AB")
        view.field.paste(nil)
        #expect(view.code == "FWT88N")

        let partial = try field(pasting: "88n")
        partial.show("FWT")
        partial.field.paste(nil)
        #expect(partial.code == "FWT88N")
    }

    /// The Mac pairing layout: 4 + 4 boxes, the code pasted with its dash.
    @Test func pasteFillsThePairingCode() throws {
        let view = try field(length: 8, pasting: "ABCD-EFGH")
        var heard: [String] = []
        view.onChange = { heard.append($0) }
        view.field.paste(nil)
        #expect(view.code == "ABCDEFGH")
        #expect(view.field.text == "ABCDEFGH")
        #expect(heard == ["ABCDEFGH"])
    }

    /// The keyboard's `.oneTimeCode` suggestion arrives as one insertion: it goes in as a
    /// paste, so the autofilled code replaces a character typed before it (it made
    /// AFWT88 before) and verifies. A single key still goes in as typed.
    @Test func autofillReplacesWhatWasTyped() throws {
        let view = try field(pasting: nil)
        var heard: [String] = []
        view.onChange = { heard.append($0) }
        view.show("A")
        let end = NSRange(location: 1, length: 0)
        #expect(view.textField(view.field, shouldChangeCharactersIn: end, replacementString: "B"))
        #expect(!view.textField(view.field, shouldChangeCharactersIn: end, replacementString: "FWT88N"))
        #expect(view.code == "FWT88N")
        #expect(view.field.text == "FWT88N")
        #expect(heard == ["FWT88N"])
    }

    /// The suggestion as Messages writes it: grouped with a space, or in the
    /// phone's own digits (an Arabic-region SMS), fills every box at once.
    @Test(arguments: [("FWT 88N", "FWT88N"), ("١٢٣ ٤٥٦", "123456"), ("ＦＷＴ８８Ｎ", "FWT88N")])
    func autofillFillsEveryBox(suggestion: String, expected: String) throws {
        let view = try field(pasting: nil)
        var heard: [String] = []
        view.onChange = { heard.append($0) }
        #expect(!view.textField(view.field, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: suggestion))
        #expect(view.code == expected)
        #expect(heard == [expected])
        #expect(EmailCodeEntry().isComplete(view.code))
    }

    /// The email's line with its code in groups pastes the code.
    @Test func pasteFindsAGroupedCodeInTheEmailLine() throws {
        let view = try field(pasting: "Your code is FWT 88N")
        view.field.paste(nil)
        #expect(view.code == "FWT88N")
    }

    /// The field asks iOS for one-time codes from Mail and Messages.
    @Test func theFieldAsksForOneTimeCodes() throws {
        let view = try field(pasting: nil)
        view.configure(characters: .alphanumeric, length: 6, contentType: .oneTimeCode)
        #expect(view.field.textContentType == .oneTimeCode)
    }

    /// Dictation revises its own words in place: the revision replaces the range
    /// it names, not more characters after it (it made FWFWT8 before).
    @Test func dictationRevisesInPlace() throws {
        let view = try field(pasting: nil)
        view.show("FW")
        #expect(!view.textField(view.field, shouldChangeCharactersIn: NSRange(location: 0, length: 2), replacementString: "FWT8"))
        #expect(view.code == "FWT8")
        // A range past the text (it changed under the keyboard) is clamped.
        #expect(!view.textField(view.field, shouldChangeCharactersIn: NSRange(location: 2, length: 9), replacementString: "88N"))
        #expect(view.code == "FW88N")
    }

    /// A caller that changes the layout gets the new length and keyboard.
    @Test func layoutChangesReachTheField() throws {
        let view = try field(pasting: "ABCD-EFGH")
        view.configure(characters: .digits, length: 4, contentType: nil)
        #expect(view.field.keyboardType == .numberPad)
        view.configure(characters: .alphanumeric, length: 8, contentType: .oneTimeCode)
        #expect(view.field.keyboardType == .asciiCapable)
        #expect(view.field.textContentType == .oneTimeCode)
        view.field.paste(nil)
        #expect(view.code == "ABCDEFGH")
    }

    /// A hold shows the menu only when Paste would paste.
    @Test func noMenuWithNothingToPaste() throws {
        #expect(try !field(pasting: nil).canPaste)
        #expect(try field(pasting: "FWT88N").canPaste)
    }

    /// While the code verifies (the boxes disabled) nothing pastes.
    @Test func noPasteWhileVerifying() throws {
        let view = try field(pasting: "FWT88N")
        view.isEnabled = false
        #expect(!view.field.canPerformAction(Self.paste, withSender: nil))
        view.field.paste(nil)
        #expect(view.code.isEmpty)
        #expect(!view.textField(view.field, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: "F"))
    }

    /// VoiceOver reads the field as "Code", its value the field's text (UIKit's text field
    /// value; the property itself stays nil), which is always the code the boxes show.
    @Test func voiceOverReadsTheCode() throws {
        let view = try field(pasting: "fwt-88n")
        #expect(view.field.isAccessibilityElement)
        #expect(view.field.accessibilityLabel == "Code")
        view.field.paste(nil)
        #expect(view.field.text == "FWT88N")
    }
}
#endif
