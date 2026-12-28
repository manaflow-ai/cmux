public import Foundation
import CmuxNextCompat

/// Lossless JSON value for opaque payloads: frontend projections, unknown
/// events, and fields this client does not model yet.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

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
        guard case .object(let members) = self else { return nil }
        let fields: [String: JSONValue] = members
        return fields[key]
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// An object's string members (other members are left out); nil for anything else.
    public var stringFields: [String: String]? {
        guard case .object(let members) = self else { return nil }
        return members.compactMapValues(\.stringValue)
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public init(_ value: Int) { self = .number(Double(value)) }

    public var objectValue: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        try JSONCoders.decode(JSONValue.self, from: data)
    }

    /// Bridges a `JSONSerialization`-compatible object graph directly without a JSON encode/decode roundtrip.
    /// Rejects non-finite numbers (`NaN`/`Infinity`) and unsupported types to match `JSONSerialization`.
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

    /// The `JSONSerialization`-compatible object graph without a JSON encode/decode roundtrip.
    public var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): NSNumber(value: value)
        case .number(let value):
            if abs(value) < 1e15, let exact = Int(exactly: value) { NSNumber(value: exact) } else { NSNumber(value: value) }
        case .string(let value): value
        case .array(let items): items.map(\.foundationObject)
        case .object(let members): members.mapValues(\.foundationObject)
        }
    }

    private static let nullBytes: [UInt8] = Array("null".utf8)
    private static let trueBytes: [UInt8] = Array("true".utf8)
    private static let falseBytes: [UInt8] = Array("false".utf8)

    /// Encodes this value directly into compact UTF-8 JSON bytes without `JSONEncoder`.
    public func compactUTF8Data(sortedKeys: Bool = false) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        appendCompactUTF8(to: &bytes, sortedKeys: sortedKeys)
        return Data(bytes)
    }

    /// Decodes `type` directly from this value's UTF-8 JSON bytes using the thread-local `JSONCoders` decoder.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONCoders.decode(type, from: compactUTF8Data(sortedKeys: false))
    }

    private func appendCompactUTF8(to bytes: inout [UInt8], sortedKeys: Bool) {
        switch self {
        case .null: bytes.append(contentsOf: Self.nullBytes)
        case .bool(let value): bytes.append(contentsOf: value ? Self.trueBytes : Self.falseBytes)
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) < 1e15, let exact = Int64(exactly: value) {
                JSONCoders.appendInt64(exact, to: &bytes)
            } else {
                bytes.append(contentsOf: String(value).utf8)
            }
        case .string(let value):
            JSONCoders.appendJSONString(value, to: &bytes)
        case .array(let items):
            bytes.append(0x5B)
            var first = true
            for item in items {
                if !first { bytes.append(0x2C) }
                first = false
                item.appendCompactUTF8(to: &bytes, sortedKeys: sortedKeys)
            }
            bytes.append(0x5D)
        case .object(let members):
            bytes.append(0x7B)
            var first = true
            if sortedKeys {
                for (key, value) in members.sorted(by: { $0.key < $1.key }) {
                    if !first { bytes.append(0x2C) }
                    first = false
                    JSONCoders.appendJSONString(key, to: &bytes)
                    bytes.append(0x3A)
                    value.appendCompactUTF8(to: &bytes, sortedKeys: true)
                }
            } else {
                for (key, value) in members {
                    if !first { bytes.append(0x2C) }
                    first = false
                    JSONCoders.appendJSONString(key, to: &bytes)
                    bytes.append(0x3A)
                    value.appendCompactUTF8(to: &bytes, sortedKeys: false)
                }
            }
            bytes.append(0x7D)
        }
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
