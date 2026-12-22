import Foundation

/// A JSON value inside a message: what a helper saves (``RemoteLayerMessage/StorageContents``). The SDK names it
/// `CmuxJSON`, for it is also what cmux's control methods take and return and each event of the stream:
///
/// ```swift
/// let reply = try await helper.cmux.call("snapshot.get")
/// let titles = reply["workspaces"].arrayValue?.compactMap { $0["title"].stringValue }
/// ```
///
/// Numbers are `Double`s, as in JSON: whole numbers up to 2^53 are exact.
public enum RemoteLayerJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([RemoteLayerJSON])
    case object([String: RemoteLayerJSON])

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
        } else if let value = try? container.decode([RemoteLayerJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: RemoteLayerJSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // A whole number goes out without a fraction (`3`, not `3.0`): ids and counts read back as integers.
            if let whole = Int64(exactly: value) {
                try container.encode(whole)
            } else {
                try container.encode(value)
            }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// The value of `key` in an object; ``null`` for a missing key or a value that is not an object.
    public subscript(key: String) -> RemoteLayerJSON {
        if case .object(let object) = self, let value = object[key] { return value }
        return .null
    }

    /// The element at `index` of an array; ``null`` past its end or for a value that is not an array.
    public subscript(index: Int) -> RemoteLayerJSON {
        if case .array(let array) = self, array.indices.contains(index) { return array[index] }
        return .null
    }

    public var isNull: Bool { self == .null }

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

    /// The number as an `Int`, when it is a whole number.
    public var intValue: Int? {
        if case .number(let value) = self { return Int(exactly: value) }
        return nil
    }

    public var arrayValue: [RemoteLayerJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: RemoteLayerJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// The value parsed from JSON text; nil when `data` is not JSON.
    public init?(json data: Data) {
        guard let value = try? JSONDecoder().decode(RemoteLayerJSON.self, from: data) else { return nil }
        self = value
    }

    /// The value as compact JSON text on one line, keys sorted.
    public var jsonText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension RemoteLayerJSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: RemoteLayerJSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, RemoteLayerJSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}
