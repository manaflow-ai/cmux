import Foundation

/// One keystroke from cmux.json, independent of the action registry's types
/// so parsing can run off the main actor. `key` uses NSMenuItem
/// key-equivalent semantics (lowercase character or function-key character),
/// the same as `CmuxNextActions.Shortcut`.
public struct ShortcutStrokeSpec: Sendable, Hashable {
    public var key: String
    public var command: Bool
    public var shift: Bool
    public var option: Bool
    public var control: Bool

    public init(key: String, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }
}

/// A parsed `shortcuts.bindings.<actionID>` value.
public enum ShortcutBinding: Sendable, Hashable {
    /// The user removed the shortcut (`null`, `""`, `none`, `clear`,
    /// `unbound`, `disabled`, or the recorder's empty-key object).
    case unbound
    case stroke(ShortcutStrokeSpec)
    /// A two-stroke chord (`["ctrl+b", "c"]`); the first key needs Command
    /// or Control.
    case chord(ShortcutStrokeSpec, ShortcutStrokeSpec)
    /// Several keys for one action (`{"any": ["ctrl+tab", "cmd+]"]}`), each
    /// a `.stroke` or a `.chord`, at least two, none twice. The first is the
    /// one menus show.
    case alternates([ShortcutBinding])
}

extension ShortcutBinding {
    /// The keys this binding gives an action, in order (none when unbound).
    public var keys: [ShortcutBinding] {
        switch self {
        case .unbound: []
        case .stroke, .chord: [self]
        case .alternates(let bindings): bindings
        }
    }
}

/// Reads and writes the cmux.json shortcut formats the old app accepts:
/// `"cmd+shift+p"`, `["ctrl+b", "c"]`, the unbind tokens, and the Settings
/// recorder's object form `{ "first": { "key": "p", "command": true, ... } }`;
/// plus next's alternates, `{"any": [...]}` with one of those keys or chords
/// per item (`{"any": ["ctrl+tab", "cmd+]", ["ctrl+b", "n"]]}`).
///
/// Rust answers each read and write (cmux-config `app_ops/shortcut.rs`, the
/// `shortcut.*` ops); this type maps the wire shapes to the enum AppKit uses.
public struct ShortcutBindingFormat {
    public init() {}

    /// Parses one binding value. Nil when the value is not a valid binding.
    public static func parse(_ value: JSONValue) -> ShortcutBinding? {
        binding(SettingsRust.answer("shortcut.parse", .object(["value": value]))["binding"])
    }

    /// The cmux.json value for `binding`, in the forms ``parse(_:)`` reads:
    /// `"cmd+]"`, `["ctrl+b", "c"]`, `{"any": [...]}`, or null.
    public static func configValue(_ binding: ShortcutBinding) -> JSONValue {
        SettingsRust.answer("shortcut.config_value", .object(["binding": wire(binding)]))["value"] ?? .null
    }

    /// Parses `cmd+shift+p`, `⌘⇧P`-style modifier tokens joined by `+`.
    public static func parseStroke(_ text: String) -> ShortcutStrokeSpec? {
        stroke(SettingsRust.answer("shortcut.parse_stroke", .object(["text": .string(text)]))["stroke"])
    }

    /// Maps a config key token to a key-equivalent character.
    static func keyEquivalent(forToken token: String) -> String? {
        SettingsRust.answer("shortcut.key_equivalent", .object(["token": .string(token)]))["key"]?.stringValue
    }

    /// The config string for a stroke (`cmd+shift+p`), as the Settings
    /// writer stores it.
    public static func configString(_ stroke: ShortcutStrokeSpec) -> String {
        SettingsRust.answer("shortcut.config_string", .object(["stroke": wire(stroke)]))["text"]?.stringValue ?? ""
    }

    private static func stroke(_ value: JSONValue?) -> ShortcutStrokeSpec? {
        guard let key = value?["key"]?.stringValue else { return nil }
        let flag = { (name: String) in value?[name]?.boolValue ?? false }
        return ShortcutStrokeSpec(key: key, command: flag("command"), shift: flag("shift"), option: flag("option"), control: flag("control"))
    }

    private static func binding(_ value: JSONValue?) -> ShortcutBinding? {
        guard let value else { return nil }
        if value["unbound"]?.boolValue == true { return .unbound }
        if let one = stroke(value["stroke"]) { return .stroke(one) }
        if let pair = value["chord"]?.arrayValue, pair.count == 2, let first = stroke(pair[0]), let second = stroke(pair[1]) {
            return .chord(first, second)
        }
        if let items = value["any"]?.arrayValue {
            let bindings = items.compactMap(binding)
            return bindings.count == items.count ? .alternates(bindings) : nil
        }
        return nil
    }

    private static func wire(_ stroke: ShortcutStrokeSpec) -> JSONValue {
        .object(["key": .string(stroke.key), "command": .bool(stroke.command), "shift": .bool(stroke.shift),
                 "option": .bool(stroke.option), "control": .bool(stroke.control)])
    }

    private static func wire(_ binding: ShortcutBinding) -> JSONValue {
        switch binding {
        case .unbound: .object(["unbound": .bool(true)])
        case .stroke(let stroke): .object(["stroke": wire(stroke)])
        case .chord(let first, let second): .object(["chord": .array([wire(first), wire(second)])])
        case .alternates(let bindings): .object(["any": .array(bindings.map(wire))])
        }
    }
}
