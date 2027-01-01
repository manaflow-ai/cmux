public import Foundation

/// A JSON value. Used for cmux.json documents and for the control socket's
/// wire format, so both agree on one representation.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(_ value: Int) { self = .number(Double(value)) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let members) = self { return members[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The number as an exact integer, or nil for fractions and non-numbers.
    public var intValue: Int? {
        guard case .number(let value) = self, value.rounded() == value, abs(value) < 1e15 else { return nil }
        return Int(value)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var isNull: Bool { self == .null }

    /// The value, or nil for JSON `null`: a read that treats an explicit `null` as absent. Write this, never
    /// `flatMap { $0.isNull ? nil : $0 }`: `JSONValue` is `ExpressibleByNilLiteral`, so that `nil` can type as
    /// `.null` and the closure hands the `null` straight back (#72495: a density action's unset of
    /// `appearance.customDensity` reached the schema check as `null` and was refused).
    public var nonNull: JSONValue? {
        if case .null = self { return Optional.none }
        return self
    }

    /// The value at a key path, or nil when any step is missing.
    public func value(at path: [String]) -> JSONValue? {
        var current = self
        for key in path {
            guard let next = current[key] else { return nil }
            current = next
        }
        return current
    }

    /// A copy holding only the values at `paths` (and the objects on the way to them): what a
    /// rules call that reads those keys needs. The settings file's root is 160 KB for some people;
    /// sent whole over the Rust bridge per row it hung the main thread for seconds (thread
    /// p1795759419, cmux#59531). An empty object when none is set.
    public func keeping(_ paths: [[String]]) -> JSONValue {
        var kept = JSONValue.object([:])
        for path in paths {
            if let value = value(at: path) { kept = kept.setting(value, at: path) }
        }
        return kept
    }

    // MARK: - Foundation bridging

    /// Bridges a `JSONSerialization` object graph. Nil for unsupported types.
    public init?(foundation object: Any) {
        switch object {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                let value = number.doubleValue
                guard value.isFinite else { return nil }
                self = .number(value)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            var items: [JSONValue] = []
            items.reserveCapacity(array.count)
            for element in array {
                guard let item = JSONValue(foundation: element) else { return nil }
                items.append(item)
            }
            self = .array(items)
        case let dictionary as [String: Any]:
            var members: [String: JSONValue] = [:]
            members.reserveCapacity(dictionary.count)
            for (key, element) in dictionary {
                guard let item = JSONValue(foundation: element) else { return nil }
                members[key] = item
            }
            self = .object(members)
        default:
            return nil
        }
    }

    /// `values` as an array, each value encoded on its own: one `encoder` refuses (a non-finite number, say) becomes
    /// `failed(value, error)` in its place instead of failing the whole array, so a list can still be read past it.
    public static func array<Value: Encodable>(encodingEach values: [Value], with encoder: JSONEncoder,
                                               failed: (Value, any Error) -> JSONValue) -> JSONValue {
        .array(values.map { value in
            do { return try parse(encoder.encode(value)) } catch { return failed(value, error) }
        })
    }

    /// The `JSONSerialization`-compatible object graph.
    public var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): NSNumber(value: value)
        case .number(let value):
            if value.rounded() == value, abs(value) < 1e15 { NSNumber(value: Int(value)) } else { NSNumber(value: value) }
        case .string(let value): value
        case .array(let items): items.map(\.foundationObject)
        case .object(let members): members.mapValues(\.foundationObject)
        }
    }

    /// Parses strict JSON text (use `JSONC.strip` first for cmux.json).
    public static func parse(_ data: Data) throws -> JSONValue {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            // Foundation also accepts UTF-16 and UTF-32, with or without a byte order mark.
            // Their first ASCII JSON token has a zero byte or starts with a UTF-16/32 BOM.
            if bytes.count >= 2, bytes[0] == 0 || bytes[1] == 0 ||
                (bytes[0] == 0xFE && bytes[1] == 0xFF) || (bytes[0] == 0xFF && bytes[1] == 0xFE) {
                let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                guard let value = JSONValue(foundation: object) else { throw CocoaError(.propertyListReadCorrupt) }
                return value
            }
            return try parseUTF8(bytes)
        }
    }

    /// Single-line JSON text with sorted keys.
    public var compactText: String {
        String(decoding: utf8JSONData(sortedKeys: true), as: UTF8.self)
    }

    /// Appends ``compactText`` to `out` (one buffer, linear in the output size).
    public func appendCompactText(to out: inout String) {
        render(into: &out, indent: nil, level: 0, base: "")
    }

    /// Pretty JSON text. `baseIndent` prefixes every line after the first so
    /// the value can be spliced into an indented document.
    public func prettyText(indentUnit: String = "  ", baseIndent: String = "") -> String {
        var out = ""
        render(into: &out, indent: indentUnit, level: 0, base: baseIndent)
        return out
    }

    /// Appends the text of this value to `out`. Every level writes into the one buffer, so the
    /// cost is linear in the output (no per-level string building and re-concatenation).
    private func render(into out: inout String, indent: String?, level: Int, base: String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .number(let value):
            if value.rounded() == value, abs(value) < 1e15 { out += String(Int(value)) } else { out += String(value) }
        case .string(let value): Self.appendQuoted(value, to: &out)
        case .array(let items):
            guard !items.isEmpty else { out += "[]"; return }
            guard let indent else {
                out += "["
                for (index, item) in items.enumerated() {
                    if index > 0 { out += "," }
                    item.render(into: &out, indent: nil, level: 0, base: base)
                }
                out += "]"
                return
            }
            let inner = base + String(repeating: indent, count: level + 1)
            out += "[\n"
            for (index, item) in items.enumerated() {
                if index > 0 { out += ",\n" }
                out += inner
                item.render(into: &out, indent: indent, level: level + 1, base: base)
            }
            out += "\n"
            out += base
            for _ in 0..<level { out += indent }
            out += "]"
        case .object(let members):
            guard !members.isEmpty else { out += "{}"; return }
            let sorted = members.sorted { $0.key < $1.key }
            guard let indent else {
                out += "{"
                for (index, member) in sorted.enumerated() {
                    if index > 0 { out += "," }
                    Self.appendQuoted(member.key, to: &out)
                    out += ":"
                    member.value.render(into: &out, indent: nil, level: 0, base: base)
                }
                out += "}"
                return
            }
            let inner = base + String(repeating: indent, count: level + 1)
            out += "{\n"
            for (index, member) in sorted.enumerated() {
                if index > 0 { out += ",\n" }
                out += inner
                Self.appendQuoted(member.key, to: &out)
                out += ": "
                member.value.render(into: &out, indent: indent, level: level + 1, base: base)
            }
            out += "\n"
            out += base
            for _ in 0..<level { out += indent }
            out += "}"
        }
    }

    /// JSON string literal for `text`.
    public static func quote(_ text: String) -> String {
        var out = ""
        appendQuoted(text, to: &out)
        return out
    }

    private static let hexDigits: [Unicode.Scalar] = Array("0123456789abcdef".unicodeScalars)

    /// Appends the JSON string literal for `text` to `out`. Escapes `"`, `\\`, `\n`, `\r`, `\t`,
    /// backspace and form feed by name, other scalars below U+0020 as `\u00xx` (lowercase hex);
    /// every other scalar is copied as is.
    public static func appendQuoted(_ text: String, to out: inout String) {
        out += "\""
        // Fast path: nothing to escape (UTF-8 continuation and lead bytes are all >= 0x80).
        guard text.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) else {
            out += text
            out += "\""
            return
        }
        let scalars = text.unicodeScalars
        var spanStart = scalars.startIndex
        var cursor = spanStart
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            let escaped: String?
            switch scalar {
            case "\"": escaped = "\\\""
            case "\\": escaped = "\\\\"
            case "\n": escaped = "\\n"
            case "\r": escaped = "\\r"
            case "\t": escaped = "\\t"
            case "\u{08}": escaped = "\\b"
            case "\u{0C}": escaped = "\\f"
            default:
                escaped = nil
            }
            if let escaped {
                if spanStart < cursor { out += String(scalars[spanStart..<cursor]) }
                out += escaped
                scalars.formIndex(after: &cursor)
                spanStart = cursor
            } else if scalar.value < 0x20 {
                if spanStart < cursor { out += String(scalars[spanStart..<cursor]) }
                out += "\\u00"
                out.unicodeScalars.append(hexDigits[Int(scalar.value >> 4)])
                out.unicodeScalars.append(hexDigits[Int(scalar.value & 0xF)])
                scalars.formIndex(after: &cursor)
                spanStart = cursor
            } else {
                scalars.formIndex(after: &cursor)
            }
        }
        if spanStart < scalars.endIndex { out += String(scalars[spanStart..<scalars.endIndex]) }
        out += "\""
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension JSONValue {
    /// A copy with `value` at `path`, creating objects along the way (a
    /// non-object in the way is replaced).
    package func setting(_ value: JSONValue, at path: [String]) -> JSONValue {
        guard let head = path.first else { return value }
        var members = objectValue ?? [:]
        members[head] = (members[head] ?? .object([:])).setting(value, at: Array(path.dropFirst()))
        return .object(members)
    }
}

public extension JSONValue {
    /// Parses a UTF-8 JSON value (including top-level fragments) off the caller's actor.
    @concurrent
    nonisolated static func parseOffMain(_ text: String) async -> JSONValue? {
        try? parse(utf8: text)
    }
}
