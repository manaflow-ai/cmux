#if canImport(AppKit)
public import AppKit
import Carbon.HIToolbox

// The key a Command or Control chord names, read the same way by every native shortcut reader (the key
// router, the binding table, the shortcut recorder, the palette, the terminal, the browser, the panels).
//
// `charactersIgnoringModifiers` and `characters(byApplyingModifiers: [])` read the selected layout's plain
// table. With an input source whose keys are not Latin (Zhuyin, Kana, 2-Set Korean, Russian, Greek,
// Arabic, Hebrew, Thai) Cmd-D reads `ㄎ`, `し`, `ㅇ` or `в`, and Pinyin's Cmd-Shift-] reads `」`, so no
// shortcut matched and every Command chord stopped working while such an input source was on.
// schemas/keymap/key-vectors.json (`app.shortcutLayout` Follow My Layout) says a key that types a non-ASCII
// character or a dead key counts as its US position; cmux-keymap and webviews/src/ui/keyStyle.ts already do
// this, and these readings are the native half. An ASCII character (US, Dvorak, Colemak, AZERTY's letters)
// stays the character the layout types.

extension NSEvent {
    /// `charactersIgnoringModifiers` as a shortcut reads it: on a Command or Control chord, a key that types
    /// a non-ASCII character (or nothing: a dead key) is its US ANSI character.
    public var shortcutCharactersIgnoringModifiers: String? {
        shortcutReading(of: isKeyEvent ? charactersIgnoringModifiers : nil)
    }

    /// `characters(byApplyingModifiers: [])` (the unshifted key) as a shortcut reads it, read again like
    /// ``shortcutCharactersIgnoringModifiers``.
    public var shortcutUnshiftedCharacters: String? {
        shortcutReading(of: isKeyEvent ? characters(byApplyingModifiers: []) : nil)
    }

    /// The character each printable key types on US ANSI QWERTY, by key code: a non-ASCII chord's key, and
    /// the keys of Keep QWERTY Positions (`Shortcut.qwertyKeys`).
    public nonisolated static let ansiKeyCharacters: [UInt16: String] = {
        let keys: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
            ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave
        ]
        return Dictionary(uniqueKeysWithValues: keys.map { (UInt16($0.value), $0.key) })
    }()

    /// Whether a key that types `text` counts as its US position in a shortcut: a non-ASCII character
    /// (`ㄎ`, `в`, `」`, `ü`) or none (a dead key). The function-key characters (arrows, F-keys,
    /// U+F700-U+F8FF) are keys by name and stay.
    public nonisolated static func shortcutReadsUSPosition(_ text: String) -> Bool {
        text.isEmpty || text.unicodeScalars.contains { !$0.isASCII && !(0xF700...0xF8FF).contains($0.value) }
    }

    private var isKeyEvent: Bool { type == .keyDown || type == .keyUp }

    private func shortcutReading(of typed: String?) -> String? {
        guard let typed, !modifierFlags.isDisjoint(with: [.command, .control]), Self.shortcutReadsUSPosition(typed),
              let position = Self.ansiKeyCharacters[keyCode] else { return typed }
        return position
    }
}
#endif
