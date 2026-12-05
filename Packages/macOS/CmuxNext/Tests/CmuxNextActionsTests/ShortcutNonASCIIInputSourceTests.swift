import AppKit
@testable import CmuxNextActions
import Testing

/// Shortcuts keep working with an input source whose keys type no ASCII: Zhuyin, Pinyin's CJK
/// punctuation, Kana, 2-Set Korean, Russian. Before, Cmd-D with Zhuyin read `ㄎ` (the plain table's
/// `charactersIgnoringModifiers`) and matched nothing, so every cmux shortcut stopped while it was on.
@MainActor @Suite struct ShortcutNonASCIIInputSourceTests {
    /// A key-down as AppKit reports it with the source on: `characters` from the layout's Command table
    /// (Latin), `charactersIgnoringModifiers` from its plain table.
    static func key(_ typed: String, code: UInt16, _ flags: NSEvent.ModifierFlags, characters: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: typed,
                                      isARepeat: false, keyCode: code))
    }

    nonisolated static let chords: [(name: String, typed: String, code: UInt16, flags: NSEvent.ModifierFlags, shortcut: String)] = [
        ("Zhuyin Cmd-D", "ㄎ", 2, [.command], "d"), ("Zhuyin Cmd-Shift-D", "ㄎ", 2, [.command, .shift], "d"),
        ("Zhuyin Cmd-1", "ㄅ", 18, [.command], "1"), ("Kana Cmd-D", "し", 2, [.command], "d"),
        ("2-Set Korean Cmd-W", "ㅈ", 13, [.command], "w"), ("Russian Cmd-T", "е", 17, [.command], "t"),
        ("Russian Ctrl-D", "в", 2, [.control], "d"), ("Pinyin Cmd-Shift-]", "」", 30, [.command, .shift], "]"),
        ("Pinyin Cmd-,", "，", 43, [.command], ",")
    ]

    @Test(arguments: chords.indices)
    func shortcutMatchesTheUSKey(_ index: Int) throws {
        let chord = Self.chords[index]
        let event = try Self.key(chord.typed, code: chord.code, chord.flags, characters: chord.shortcut)
        let shortcut = Shortcut(chord.shortcut, modifiers: chord.flags)
        #expect(shortcut.matches(event), "\(chord.name)")
        #expect(ActionRegistry.shortcuts(for: event, qwerty: false).contains(shortcut), "\(chord.name)")
        #expect(!ActionRegistry.shortcuts(for: event, qwerty: false).contains { $0.key == chord.typed }, "\(chord.name)")
        #expect(ShortcutRecorder.shortcut(for: event).key == chord.shortcut, "\(chord.name) records its US key")
    }

    /// The registry resolves the default shortcut through the same reading: Zhuyin Cmd-N is New Workspace.
    @Test func registryResolvesZhuyinChord() throws {
        let registry = ActionRegistry.standard()
        for descriptor in ActionCatalog.all { registry.bind(descriptor.id) {} }
        let us = try Self.key("n", code: 45, [.command], characters: "n")
        let zhuyin = try Self.key("ㄙ", code: 45, [.command], characters: "n")
        let expected = try #require(registry.resolveShortcut(for: us))
        #expect(registry.resolveShortcut(for: zhuyin)?.id == expected.id)
    }

    /// Plain typing keeps the character: the input method composes it.
    @Test func typingIsNotAShortcut() throws {
        let event = try Self.key("ㄎ", code: 2, [], characters: "ㄎ")
        #expect(!Shortcut("d", modifiers: []).matches(event))
        #expect(ActionRegistry.shortcuts(for: event, qwerty: false).first == Shortcut("ㄎ", modifiers: []))
    }
}
