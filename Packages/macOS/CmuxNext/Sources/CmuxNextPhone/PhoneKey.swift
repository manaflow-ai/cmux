/// A named key an agent presses on the phone's hardware keyboard (`phone.key`, `ip_press_key`).
public enum PhoneKey: String, Sendable, Hashable, Codable, CaseIterable {
    case `return`, delete, escape, tab, space, up, down, left, right, home, end

    /// The most presses one `phone.key` makes (`cmux-phone-core`'s `MAX_REPEAT`).
    public static let maxRepeat = 100

    /// The USB HID keyboard usage (page 0x07) the simulator's keyboard takes. `cmux-phone-core`'s `key_usages`
    /// answers it first; this table serves a linked rules library from before it.
    public var usage: UInt32 {
        switch self {
        case .return: 0x28
        case .escape: 0x29
        case .delete: 0x2A
        case .tab: 0x2B
        case .space: 0x2C
        case .home: 0x4A
        case .end: 0x4D
        case .right: 0x4F
        case .left: 0x50
        case .down: 0x51
        case .up: 0x52
        }
    }
}

/// The modifiers held around a ``PhoneKey`` press.
public struct PhoneKeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let shift = PhoneKeyModifiers(rawValue: 1 << 0)
    public static let control = PhoneKeyModifiers(rawValue: 1 << 1)
    public static let option = PhoneKeyModifiers(rawValue: 1 << 2)
    public static let command = PhoneKeyModifiers(rawValue: 1 << 3)

    /// The wire names, in a stable order (`shift`, `control`, `option`, `command`).
    public static let named: [(name: String, modifier: PhoneKeyModifiers)] = [
        ("shift", .shift), ("control", .control), ("option", .option), ("command", .command),
    ]

    /// The modifiers named in `names` (`cmd`, `ctrl`, `alt` read as command, control, option); nil when one
    /// name is none of them.
    public init?(names: [String]) {
        var set = PhoneKeyModifiers()
        for name in names.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) where !name.isEmpty {
            switch name {
            case "shift": set.insert(.shift)
            case "control", "ctrl": set.insert(.control)
            case "option", "alt", "opt": set.insert(.option)
            case "command", "cmd": set.insert(.command)
            default: return nil
            }
        }
        self = set
    }

    public var names: [String] { Self.named.filter { contains($0.modifier) }.map(\.name) }
}
