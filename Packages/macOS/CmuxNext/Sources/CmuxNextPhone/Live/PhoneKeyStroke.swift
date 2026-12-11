/// One key press (down then up) on the simulator's hardware keyboard: a USB
/// HID keyboard usage with the modifiers held around it.
public struct PhoneKeyStroke: Sendable, Hashable {
    public var usage: UInt32
    public var shift: Bool
    public var command: Bool
    public var control: Bool
    public var option: Bool

    public init(usage: UInt32, shift: Bool = false, command: Bool = false, control: Bool = false, option: Bool = false) {
        self.usage = usage
        self.shift = shift
        self.command = command
        self.control = control
        self.option = option
    }

    /// `key` with `modifiers` held.
    public init(_ key: PhoneKey, modifiers: PhoneKeyModifiers) {
        self.init(usage: key.usage, shift: modifiers.contains(.shift), command: modifiers.contains(.command),
                  control: modifiers.contains(.control), option: modifiers.contains(.option))
    }

    /// The HID usages of the modifiers held, in press order (Command, Control, Option, Shift; released in reverse).
    var modifierUsages: [UInt32] {
        [(command, UInt32(0xE3)), (control, 0xE0), (option, 0xE2), (shift, 0xE1)].filter(\.0).map(\.1)
    }
}
