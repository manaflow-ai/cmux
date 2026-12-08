import AppKit
import CmuxNextCompat
import Testing

/// A Command or Control chord with an input source whose keys are not ASCII reads the key's US position
/// (schemas/keymap/key-vectors.json, Follow My Layout). Before, Cmd-D with Zhuyin read `ㄎ` and every
/// shortcut stopped working while Pinyin, Zhuyin, Kana, 2-Set Korean or Russian was on.
@MainActor @Suite struct ShortcutKeyCharactersTests {
    /// A key-down as AppKit reports it: `charactersIgnoringModifiers` from the layout's plain table.
    static func key(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags, characters: String? = nil) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters ?? typed, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    /// The typed character of each input source on a key, as macOS reports it (read on macOS 26 with each source on).
    nonisolated static let sources: [(name: String, typed: String, code: UInt16, us: String)] = [
        ("Zhuyin Cmd-D", "ㄎ", 2, "d"), ("Zhuyin Cmd-1", "ㄅ", 18, "1"), ("Kana Cmd-D", "し", 2, "d"),
        ("2-Set Korean Cmd-D", "ㅇ", 2, "d"), ("Russian Cmd-C", "с", 8, "c"), ("Greek Cmd-D", "δ", 2, "d"),
        ("Hebrew Cmd-D", "ג", 2, "d"), ("Arabic Cmd-D", "ي", 2, "d"), ("Thai Cmd-D", "ก", 2, "d"),
        ("Pinyin Cmd-Shift-]", "」", 30, "]"), ("Pinyin Cmd-,", "，", 43, ","), ("QWERTZ Cmd-ü", "ü", 33, "[")
    ]

    @Test(arguments: sources.indices)
    func commandChordReadsTheUSKey(_ index: Int) throws {
        let source = Self.sources[index]
        let event = try Self.key(source.typed, code: source.code, .command)
        #expect(event.shortcutCharactersIgnoringModifiers == source.us, "\(source.name)")
    }

    @Test(arguments: sources.indices)
    func controlChordReadsTheUSKey(_ index: Int) throws {
        let source = Self.sources[index]
        let event = try Self.key(source.typed, code: source.code, [.control, .shift])
        #expect(event.shortcutCharactersIgnoringModifiers == source.us, "\(source.name)")
    }

    /// Typing (no Command or Control) keeps the layout's character: the input method gets it.
    @Test(arguments: sources.indices)
    func typingKeepsTheCharacter(_ index: Int) throws {
        let source = Self.sources[index]
        for flags: NSEvent.ModifierFlags in [[], [.shift], [.option]] {
            let event = try Self.key(source.typed, code: source.code, flags)
            #expect(event.shortcutCharactersIgnoringModifiers == source.typed, "\(source.name) \(flags)")
        }
    }

    /// An ASCII layout keeps the character it types: Dvorak's Cmd at the US D key is Cmd-E.
    @Test func asciiLayoutsFollowTheirCharacter() throws {
        #expect(try Self.key("e", code: 2, .command).shortcutCharactersIgnoringModifiers == "e")
        #expect(try Self.key("q", code: 0, .command).shortcutCharactersIgnoringModifiers == "q")
        #expect(try Self.key("}", code: 30, [.command, .shift]).shortcutCharactersIgnoringModifiers == "}")
    }

    /// Arrows and the other function keys are keys by name (U+F700 on), never a US position.
    @Test func functionKeysStay() throws {
        let left = String(Character(UnicodeScalar(UInt32(NSLeftArrowFunctionKey))!))
        #expect(try Self.key(left, code: 123, .command).shortcutCharactersIgnoringModifiers == left)
        #expect(!NSEvent.shortcutReadsUSPosition(left))
        #expect(NSEvent.shortcutReadsUSPosition(""))
        #expect(NSEvent.shortcutReadsUSPosition("ㄎ"))
        #expect(!NSEvent.shortcutReadsUSPosition("d"))
    }

    /// A key with no US character (a keypad key) keeps the typed character.
    @Test func keyWithoutAUSCharacterStays() throws {
        #expect(try Self.key("ㄎ", code: 82, .command).shortcutCharactersIgnoringModifiers == "ㄎ")
    }

    /// The edit shortcuts of a text field in a menu (`menuEditAction`) read the same key.
    @Test func menuEditShortcutsWithZhuyin() throws {
        #expect(try Self.key("ㄏ", code: 8, .command).menuEditAction == #selector(NSText.copy(_:)))
        #expect(try Self.key("ㄒ", code: 9, .command).menuEditAction == #selector(NSText.paste(_:)))
        #expect(try Self.key("ㄈ", code: 6, [.command, .shift]).menuEditAction == Selector(("redo:")))
    }

    @Test func ansiTableCoversEveryLetterOnce() {
        let letters = Set("abcdefghijklmnopqrstuvwxyz".map(String.init))
        #expect(letters.isSubset(of: Set(NSEvent.ansiKeyCharacters.values)))
        #expect(NSEvent.ansiKeyCharacters.count == Set(NSEvent.ansiKeyCharacters.values).count)
        #expect(NSEvent.ansiKeyCharacters[2] == "d")
    }
}
