import CmuxNextCompat
public import Foundation

/// A JSON-shaped value returned from page JavaScript. Engines convert their
/// native results (Foundation objects for WebKit, CDP JSON for CEF) into this,
/// so automation output is identical across engines.
public nonisolated enum BrowserJSValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([BrowserJSValue])
    case object([String: BrowserJSValue])

    /// Converts a Foundation value from WebKit. Unknown types become `.null`.
    public init(foundation value: Any?) {
        switch value {
        case nil, is NSNull:
            self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let date as Date:
            self = .number(date.timeIntervalSince1970 * 1000)
        case let array as [Any]:
            self = .array(array.map { BrowserJSValue(foundation: $0) })
        case let dictionary as [String: Any]:
            self = .object(dictionary.mapValues { BrowserJSValue(foundation: $0) })
        default:
            self = .null
        }
    }

    /// Foundation representation, for passing arguments into WebKit.
    public var foundationValue: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.foundationValue)
        case .object(let values): values.mapValues(\.foundationValue)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// Encodes this value directly to UTF-8 JSON bytes without building a Foundation object graph.
    /// Returns `nil` if any nested number is non-finite (`NaN`/`Infinity`).
    public func jsonData() -> Data? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        guard appendJSON(to: &bytes) else { return nil }
        return Data(bytes)
    }

    private func appendJSON(to bytes: inout [UInt8]) -> Bool {
        switch self {
        case .null:
            bytes.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
            return true
        case .bool(let value):
            bytes.append(contentsOf: value ? [0x74, 0x72, 0x75, 0x65] : [0x66, 0x61, 0x6C, 0x73, 0x65])
            return true
        case .number(let value):
            guard value.isFinite else { return false }
            if value == 0 {
                bytes.append(0x30)
            } else if abs(value) < 9_007_199_254_740_992, let exact = Int64(exactly: value) {
                bytes.append(contentsOf: String(exact).utf8)
            } else {
                bytes.append(contentsOf: String(value).utf8)
            }
            return true
        case .string(let value):
            JSONCoders.appendJSONString(value, to: &bytes)
            return true
        case .array(let items):
            bytes.append(0x5B)
            for (index, item) in items.enumerated() {
                if index > 0 { bytes.append(0x2C) }
                if !item.appendJSON(to: &bytes) { return false }
            }
            bytes.append(0x5D)
            return true
        case .object(let members):
            bytes.append(0x7B)
            var first = true
            for (key, value) in members {
                if !first { bytes.append(0x2C) }
                first = false
                JSONCoders.appendJSONString(key, to: &bytes)
                bytes.append(0x3A)
                if !value.appendJSON(to: &bytes) { return false }
            }
            bytes.append(0x7D)
            return true
        }
    }
}
