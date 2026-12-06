import AppKit
@testable import CmuxNextTerminal
import Testing

/// A terminal's Command chords for a TUI that reads the mouse (Cmd-Z, Cmd-Shift-Z, Cmd-A) and Ghostty
/// host keybinds by character, with Zhuyin or Russian on: their keys type `ㄈ`, `я` or `ㄇ` without Command.
@MainActor @Suite struct TerminalKeyEquivalentNonASCIIInputTests {
    static func key(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: typed, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    @Test func programChordsReadTheUSKey() throws {
        #expect(TerminalKeyEquivalent.programChord(try Self.key("ㄈ", code: 6, .command)) == "super+z")
        #expect(TerminalKeyEquivalent.programChord(try Self.key("я", code: 6, [.command, .shift])) == "super+shift+z")
        #expect(TerminalKeyEquivalent.programChord(try Self.key("ㄇ", code: 0, .command)) == "super+a")
        #expect(TerminalKeyEquivalent.programChord(try Self.key("ㄇ", code: 0, [])) == nil)
    }
}
