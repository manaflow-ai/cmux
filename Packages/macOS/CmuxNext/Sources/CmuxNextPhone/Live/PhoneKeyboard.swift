import AppKit

/// USB HID keyboard usages for a US layout: what typed text and Mac key
/// codes become on the simulator's hardware keyboard (`cmux-phone-core`'s
/// ops `key_strokes` and `mac_key_usage`).
struct PhoneKeyboard {
    private struct Stroke: Decodable {
        let usage: UInt32
        let shift: Bool
    }

    /// The key strokes that type `text`, or nil when a character has no US
    /// key (the backend then pastes the text instead).
    func strokes(for text: String) -> [PhoneKeyStroke]? {
        guard let strokes = try? PhoneRules.decode([Stroke]?.self, "strokes", "key_strokes", ["text": text], what: "the key strokes")
        else { return nil }
        return strokes.map { PhoneKeyStroke(usage: $0.usage, shift: $0.shift) }
    }

    private struct KeyUsages: Decodable {
        let key: UInt32
        let modifiers: [UInt32]
        let repeatCount: Int

        enum CodingKeys: String, CodingKey {
            case key, modifiers
            case repeatCount = "repeat"
        }
    }

    /// The strokes that press `key` with `modifiers` held, `count` times (1...100; `cmux-phone-core`'s
    /// `key_usages`, else this module's table when the linked rules predate it).
    func strokes(for key: PhoneKey, modifiers: PhoneKeyModifiers, count: Int) -> [PhoneKeyStroke] {
        let fields: [String: Any] = ["key": key.rawValue, "modifiers": modifiers.names.joined(separator: ","), "repeat": max(1, count)]
        if let usages = try? PhoneRules.decode(KeyUsages.self, "usages", "key_usages", fields, what: "the key usages") {
            let held = Set(usages.modifiers)
            let stroke = PhoneKeyStroke(usage: usages.key, shift: held.contains(0xE1), command: held.contains(0xE3),
                                        control: held.contains(0xE0), option: held.contains(0xE2))
            return Array(repeating: stroke, count: max(1, usages.repeatCount))
        }
        return Array(repeating: PhoneKeyStroke(key, modifiers: modifiers), count: min(max(1, count), PhoneKey.maxRepeat))
    }

    /// The HID usage for a Mac virtual key code (`NSEvent.keyCode`); nil for
    /// keys the simulator has no use for.
    func usage(forMacKeyCode code: UInt16) -> UInt32? {
        if let modifier = Self.modifiers[code] { return modifier.usage }
        return (try? PhoneRules.decode(UInt32?.self, "usage", "mac_key_usage", ["code": code], what: "the key usage")) ?? nil
    }

    /// The modifier flag a Mac modifier key code sets (Shift, Control, Option; left and right), or nil.
    /// Command is not here: Command chords stay with cmux.
    static func modifierFlag(forMacKeyCode code: UInt16) -> NSEvent.ModifierFlags? {
        modifiers[code]?.flag
    }

    /// kVK_Shift, kVK_RightShift, kVK_Control, kVK_RightControl, kVK_Option, kVK_RightOption to their
    /// HID keyboard usages (left 0xE0-0xE2, right 0xE4-0xE6), as `SimulatorKitHID` sends Shift (0xE1)
    /// for typed text. AppKit glue: these keys reach the view only as `flagsChanged`.
    private static let modifiers: [UInt16: (usage: UInt32, flag: NSEvent.ModifierFlags)] = [
        56: (0xE1, .shift), 60: (0xE5, .shift),
        59: (0xE0, .control), 62: (0xE4, .control),
        58: (0xE2, .option), 61: (0xE6, .option),
    ]
}
