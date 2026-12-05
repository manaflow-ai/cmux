import AppKit
import CmuxNextPalette
import Testing

/// The palette's own chords (Cmd-W closes the row's object, Cmd-K its Actions menu, Cmd-1 to Cmd-3
/// its scopes) with Zhuyin on, where those keys type `ㄊ`, `ㄜ` and `ㄅ` without Command.
@MainActor @Suite struct PaletteKeyMapNonASCIIInputTests {
    static func key(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: typed, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    @Test func zhuyinPaletteChords() throws {
        #expect(PaletteKeyMap.isCloseItem(try Self.key("ㄊ", code: 13)))
        #expect(PaletteKeyMap.isActionsKey(try Self.key("ㄜ", code: 40)))
        #expect(PaletteKeyMap.scopeSegment(for: try Self.key("ㄅ", code: 18)) != nil)
        #expect(PaletteKeyMap.scopeSegment(for: try Self.key("ㄅ", code: 18)) == PaletteKeyMap.scopeSegment(for: try Self.key("1", code: 18)))
        #expect(!PaletteKeyMap.isCloseItem(try Self.key("ㄊ", code: 13, [])))
    }
}
