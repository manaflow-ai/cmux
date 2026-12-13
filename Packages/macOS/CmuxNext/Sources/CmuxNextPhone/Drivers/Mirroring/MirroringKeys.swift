import Foundation

/// Mac virtual key codes (US ANSI layout) for what iPhone Mirroring passes to the phone's keyboard. Each
/// typed character goes as its own key with its text attached, so a character on no ANSI key still carries
/// its text (key code 0).
struct MirroringKeys: Sendable {
    /// CGEventFlags bits.
    static let shift: UInt64 = 0x20000
    static let control: UInt64 = 0x40000
    static let option: UInt64 = 0x80000
    static let command: UInt64 = 0x100000

    static let returnKey: UInt16 = 36
    static let tab: UInt16 = 48
    static let space: UInt16 = 49
    static let delete: UInt16 = 51
    static let escape: UInt16 = 53
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
    static let home: UInt16 = 115
    static let end: UInt16 = 119

    /// The named keys of `phone.key` (return, delete, escape, tab, space, arrows, home, end).
    static func named(_ name: String) -> UInt16? {
        switch name {
        case "return", "enter": returnKey
        case "delete", "backspace": delete
        case "escape": escape
        case "tab": tab
        case "space": space
        case "up": up
        case "down": down
        case "left": left
        case "right": right
        case "home": home
        case "end": end
        default: nil
        }
    }

    /// The modifier names of `phone.key` as CGEventFlags; nil for an unknown name.
    static func flags(_ names: [String]) -> UInt64? {
        var flags: UInt64 = 0
        for name in names {
            switch name {
            case "shift": flags |= shift
            case "control": flags |= control
            case "option": flags |= option
            case "command": flags |= command
            default: return nil
            }
        }
        return flags
    }

    private static let unshifted: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, " ": 49,
        "\n": 36, "\r": 36, "\t": 48,
    ]
    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// The key code and whether shift is held for `character`; nil for one on no US ANSI key.
    static func key(for character: Character) -> (code: UInt16, shift: Bool)? {
        if let code = unshifted[character] { return (code, false) }
        if let base = shifted[character], let code = unshifted[base] { return (code, true) }
        if character.isUppercase, let lower = character.lowercased().first, let code = unshifted[lower] { return (code, true) }
        return nil
    }
}
