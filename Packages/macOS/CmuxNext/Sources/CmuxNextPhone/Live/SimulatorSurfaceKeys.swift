import Foundation

/// The phone's keys as the simulator's HID keyboard usages: DOM `code` names (a US keyboard) and
/// the rd `modifiers` mask a phone's viewer sends with each key (hostd `input.full`).
extension SimulatorSurfaceServer.Session {
    /// The HID usages of the modifiers in an rd `modifiers` mask (Shift 1, Control 2, Option 4,
    /// Command 8; `RemoteBrowserWire.Modifiers`).
    static func modifierUsages(_ mask: Int) -> [UInt32] {
        [(1, 0xE1), (2, 0xE0), (4, 0xE2), (8, 0xE3)].compactMap { bit, usage in mask & bit != 0 ? UInt32(usage) : nil }
    }

    /// The HID keyboard usage of a DOM `code` name (a US keyboard), or nil for a key the
    /// simulator has no use for.
    static func keyUsage(_ code: String) -> UInt32? {
        if code.hasPrefix("Key"), code.count == 4, let letter = code.unicodeScalars.last, ("A"..."Z").contains(letter) {
            return 0x04 + letter.value - 0x41
        }
        if code.hasPrefix("Digit"), code.count == 6, let digit = code.unicodeScalars.last, ("0"..."9").contains(digit) {
            return digit == "0" ? 0x27 : 0x1E + digit.value - 0x31
        }
        return namedKeys[code]
    }

    private static let namedKeys: [String: UInt32] = [
        "Enter": 0x28, "Escape": 0x29, "Backspace": 0x2A, "Tab": 0x2B, "Space": 0x2C,
        "Minus": 0x2D, "Equal": 0x2E, "BracketLeft": 0x2F, "BracketRight": 0x30, "Backslash": 0x31,
        "Semicolon": 0x33, "Quote": 0x34, "Backquote": 0x35, "Comma": 0x36, "Period": 0x37, "Slash": 0x38,
        "Delete": 0x4C, "ArrowRight": 0x4F, "ArrowLeft": 0x50, "ArrowDown": 0x51, "ArrowUp": 0x52,
    ]
}
