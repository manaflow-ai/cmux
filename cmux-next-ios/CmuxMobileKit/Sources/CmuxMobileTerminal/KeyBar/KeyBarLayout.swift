import Foundation

/// A key the person made (Customize Keys → New Custom Key): it types its
/// text, or sends its keystrokes, written as the Mac's shortcuts are
/// (`ctrl+a`, `esc`, `f5`; several strokes separated by spaces).
struct KeyBarCustomKey: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        /// Types `value` as text.
        case text
        /// Sends `value` as keystrokes (`KeyBarStroke.parse`).
        case keys
    }

    var id: UUID
    /// The key's label in the row.
    var title: String
    var kind: Kind
    var value: String
    /// Text keys only: Return after the text (a command that runs at once).
    var pressesReturn: Bool

    init(id: UUID = UUID(), title: String, kind: Kind, value: String, pressesReturn: Bool = false) {
        self.id = id
        self.title = title
        self.kind = kind
        self.value = value
        self.pressesReturn = pressesReturn
    }

    /// Why the key cannot be saved, or nil when it can.
    var problem: KeyBarCustomKeyProblem? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .noTitle }
        switch kind {
        case .text:
            return value.isEmpty && !pressesReturn ? .noText : nil
        case .keys:
            switch KeyBarStroke.parse(value) {
            case .success: return nil
            case .failure(let error): return .keys(error)
            }
        }
    }
}

enum KeyBarCustomKeyProblem: Error, Equatable, Sendable {
    case noTitle
    case noText
    case keys(KeyBarStrokeError)
}

/// One keystroke of a custom key: a physical key (HID usage) and its
/// modifiers, with the text the key types when it is a character key.
struct KeyBarStroke: Hashable, Sendable {
    let usage: UInt16
    let mods: TerminalKeyMods
    /// The character the key types (nil for Esc, arrows, F-keys and the like).
    let character: Character?

    /// What Ghostty's encoder gets for this stroke: a press and a release.
    var actions: [TerminalInputAction] {
        guard let character else {
            let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods)
            return [.key(event), .key(event.released)]
        }
        let lower = String(character).lowercased()
        // As the router's own chords: a Control chord carries the lower-case
        // letter; Shift alone types the upper-case one.
        let typed = mods.contains(.shift) && !mods.contains(.control) ? lower.uppercased() : lower
        let event = TerminalKeyEvent(keyCode: TerminalHIDUsage.ghosttyKeyCode(usage), mods: mods, text: typed,
                                     unshiftedCodepoint: lower.unicodeScalars.first?.value ?? 0)
        return [.key(event), .key(event.released)]
    }

    /// Strokes written as the Mac's shortcuts: `ctrl+a`, `alt+shift+left`,
    /// `esc`, `f5`; several separated by spaces (`ctrl+b c`). Modifiers:
    /// ctrl/control/⌃, alt/opt/option/⌥, shift/⇧, cmd/command/⌘. An
    /// upper-case letter is that letter with Shift.
    static func parse(_ text: String) -> Result<[KeyBarStroke], KeyBarStrokeError> {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return .failure(.empty) }
        guard words.count <= maxStrokes else { return .failure(.tooMany) }
        var strokes: [KeyBarStroke] = []
        for word in words {
            switch stroke(word) {
            case .success(let stroke): strokes.append(stroke)
            case .failure(let error): return .failure(error)
            }
        }
        return .success(strokes)
    }

    /// At most this many strokes in one key.
    static let maxStrokes = 16

    private static func stroke(_ word: String) -> Result<KeyBarStroke, KeyBarStrokeError> {
        // `ctrl++` is Control with the + key: the last part may be "+" itself.
        var parts = word.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        if word.hasSuffix("++") {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let keyName = parts.popLast(), !keyName.isEmpty else { return .failure(.unknownKey(word)) }
        var mods: TerminalKeyMods = []
        for part in parts {
            guard let mod = modifierNames[part.lowercased()] else { return .failure(.unknownModifier(part)) }
            mods.insert(mod)
        }
        if let usage = namedKeys[keyName.lowercased()] {
            return .success(KeyBarStroke(usage: usage, mods: mods, character: nil))
        }
        if let function = functionKey(keyName.lowercased()) {
            return .success(KeyBarStroke(usage: function, mods: mods, character: nil))
        }
        guard keyName.count == 1, let character = keyName.first else { return .failure(.unknownKey(keyName)) }
        if let key = characterKey(character) {
            let (usage, shifted) = key
            if shifted { mods.insert(.shift) }
            return .success(KeyBarStroke(usage: usage, mods: mods, character: shifted ? unshifted[character] ?? character : character))
        }
        return .failure(.unknownKey(keyName))
    }

    private static let modifierNames: [String: TerminalKeyMods] = [
        "ctrl": .control, "control": .control, "⌃": .control, "^": .control,
        "alt": .alternate, "opt": .alternate, "option": .alternate, "meta": .alternate, "⌥": .alternate,
        "shift": .shift, "⇧": .shift,
        "cmd": .command, "command": .command, "⌘": .command,
    ]

    private static let namedKeys: [String: UInt16] = [
        "esc": TerminalHIDUsage.escape, "escape": TerminalHIDUsage.escape,
        "tab": TerminalHIDUsage.tab,
        "enter": TerminalHIDUsage.enter, "return": TerminalHIDUsage.enter,
        "space": TerminalHIDUsage.space,
        "backspace": TerminalHIDUsage.backspace, "bs": TerminalHIDUsage.backspace,
        "delete": TerminalHIDUsage.forwardDelete, "del": TerminalHIDUsage.forwardDelete,
        "insert": TerminalHIDUsage.insert, "ins": TerminalHIDUsage.insert,
        "up": TerminalHIDUsage.up, "down": TerminalHIDUsage.down,
        "left": TerminalHIDUsage.left, "right": TerminalHIDUsage.right,
        "home": TerminalHIDUsage.home, "end": TerminalHIDUsage.end,
        "pageup": TerminalHIDUsage.pageUp, "pgup": TerminalHIDUsage.pageUp,
        "pagedown": TerminalHIDUsage.pageDown, "pgdn": TerminalHIDUsage.pageDown,
    ]

    /// F1-F24 by HID usage.
    static func functionKey(_ name: String) -> UInt16? {
        guard name.hasPrefix("f"), let number = Int(name.dropFirst()) else { return nil }
        switch number {
        case 1...12: return UInt16(0x3A + number - 1)
        case 13...24: return UInt16(0x68 + number - 13)
        default: return nil
        }
    }

    /// The US-layout shifted characters and the key under each.
    private static let unshifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "~": "`", "<": ",", ">": ".", "?": "/",
    ]

    /// A printable ASCII character's key, and whether it needs Shift.
    private static func characterKey(_ character: Character) -> (UInt16, Bool)? {
        if character.isUppercase, character.isASCII, let usage = TerminalHIDUsage.usage(forASCII: character) {
            return (usage, true)
        }
        if let base = unshifted[character], let usage = TerminalHIDUsage.usage(forASCII: base) {
            return (usage, true)
        }
        if let usage = TerminalHIDUsage.usage(forASCII: character) { return (usage, false) }
        return nil
    }
}

enum KeyBarStrokeError: Error, Equatable, Sendable {
    case empty
    case tooMany
    case unknownKey(String)
    case unknownModifier(String)
}

/// The scroller's keys in the person's order, kept on this device
/// (`UserDefaults`, never synced: another phone keeps its own row).
struct KeyBarLayout: Equatable, Sendable {
    var keys: [KeyBarKey]

    init(keys: [KeyBarKey]) {
        self.keys = keys
    }

    /// classic cmux iOS's row (`KeyBarKey.row`).
    static let standard = KeyBarLayout(keys: KeyBarKey.row)

    var isStandard: Bool { keys == KeyBarKey.row }

    /// The catalog keys not in the row yet, by section.
    func available(_ section: KeyBarCatalogSection) -> [KeyBarKey] {
        section.keys.filter { !keys.contains($0) }
    }

    mutating func add(_ key: KeyBarKey) {
        guard key != .composer else { return }
        if case .custom(let custom) = key, let index = keys.firstIndex(where: { $0.customID == custom.id }) {
            keys[index] = key
            return
        }
        guard !keys.contains(key) else { return }
        keys.append(key)
    }

    mutating func remove(atOffsets offsets: IndexSet) {
        for index in offsets.sorted(by: >) where keys.indices.contains(index) {
            keys.remove(at: index)
        }
    }

    /// `List`'s move: the keys at `offsets` go before the key now at `destination`.
    mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let moving = offsets.sorted().filter { keys.indices.contains($0) }.map { keys[$0] }
        let before = offsets.filter { $0 < destination }.count
        remove(atOffsets: offsets)
        let at = max(0, min(keys.count, destination - before))
        keys.insert(contentsOf: moving, at: at)
    }

    // MARK: Stored form

    /// One stored key: a built-in key by its identifier, or a custom key.
    private enum Entry: Codable {
        case builtin(String)
        case custom(KeyBarCustomKey)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let id = try? container.decode(String.self) {
                self = .builtin(id)
            } else {
                self = .custom(try container.decode(KeyBarCustomKey.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .builtin(let id): try container.encode(id)
            case .custom(let key): try container.encode(key)
            }
        }
    }

    private struct Stored: Codable {
        var version = 1
        var keys: [Entry]
    }

    func encoded() -> Data {
        let entries: [Entry] = keys.map {
            if case .custom(let custom) = $0 { .custom(custom) } else { .builtin($0.identifier) }
        }
        return (try? JSONEncoder().encode(Stored(keys: entries))) ?? Data()
    }

    /// The stored row; the standard row when there is none or it cannot be
    /// read. Keys this build does not know, repeats and the pinned compose
    /// key are dropped.
    static func decoded(_ data: Data?) -> KeyBarLayout {
        guard let data, let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.version == 1 else {
            return .standard
        }
        var keys: [KeyBarKey] = []
        for entry in stored.keys {
            let key: KeyBarKey? = switch entry {
            case .builtin(let id): KeyBarKey(identifier: id)
            case .custom(let custom): .custom(custom)
            }
            guard let key, key != .composer, !keys.contains(key) else { continue }
            keys.append(key)
        }
        return KeyBarLayout(keys: keys)
    }
}

/// The catalog of built-in keys Customize Keys offers, in sections.
enum KeyBarCatalogSection: String, CaseIterable, Sendable, Identifiable {
    case modifiers, keys, navigation, control, function, symbols, agents, app

    var id: String { rawValue }

    var title: String {
        switch self {
        case .modifiers: String(localized: "Modifiers", bundle: .module)
        case .keys: String(localized: "Keys", bundle: .module)
        case .navigation: String(localized: "Arrows and Navigation", bundle: .module)
        case .control: String(localized: "Control Keys", bundle: .module)
        case .function: String(localized: "Function Keys", bundle: .module)
        case .symbols: String(localized: "Symbols", bundle: .module)
        case .agents: String(localized: "Agents", bundle: .module)
        case .app: String(localized: "App", bundle: .module)
        }
    }

    var keys: [KeyBarKey] {
        switch self {
        case .modifiers: [.control, .alternate, .command, .shift]
        case .keys: [.escape, .tab, .returnKey, .paste]
        case .navigation: [.up, .down, .left, .right, .home, .end, .pageUp, .pageDown]
        case .control: "abcdefghijklmnopqrstuvwxyz".map { KeyBarKey.chord($0) }
        case .function: (1...12).map { KeyBarKey.function($0) }
        case .symbols: KeyBarKey.catalogSymbols.map { KeyBarKey.symbol($0) }
        case .agents: [.launcher(.claude), .launcher(.codex), .launcher(.ollama)]
        case .app: [.zoomOut, .zoomIn, .hideChrome]
        }
    }
}

extension KeyBarKey {
    /// Symbols the catalog offers (the row's own five first).
    static let catalogSymbols = ["~", "$", "/", "@", "|", "-", "_", "\\", "*", "&", "`", "#", "%", "=", ":", ";", "!", "?", "<", ">"]

    /// Every built-in key, for reading a stored row back.
    static let builtins: [KeyBarKey] = KeyBarCatalogSection.allCases.flatMap(\.keys)
        + KeyBarKey.row.filter { key in !KeyBarCatalogSection.allCases.contains { $0.keys.contains(key) } }

    private static let byIdentifier: [String: KeyBarKey] = Dictionary(
        builtins.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })

    /// A built-in key by its stable identifier (`identifier`).
    init?(identifier: String) {
        guard let key = Self.byIdentifier[identifier] else { return nil }
        self = key
    }

    var customID: UUID? {
        if case .custom(let custom) = self { custom.id } else { nil }
    }
}
