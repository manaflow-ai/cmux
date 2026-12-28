public import Foundation

private protocol OptionalAnyBox {
    nonisolated var unwrappedAny: Any? { get }
}

extension Optional: OptionalAnyBox {
    nonisolated var unwrappedAny: Any? {
        switch self {
        case .none: return nil
        case .some(let value): return value
        }
    }
}

public nonisolated extension JSONCoders {
    private static let nullBytes: [UInt8] = Array("null".utf8)
    private static let trueBytes: [UInt8] = Array("true".utf8)
    private static let falseBytes: [UInt8] = Array("false".utf8)

    /// Serializes a JSON-compatible Foundation object graph (`NSNull`, `Optional`, `Bool`, finite
    /// integers/floats/`NSNumber`, `String`, `[Any]`, `[String: Any]`) directly into UTF-8 bytes
    /// without `JSONSerialization`. Returns `nil` for unsupported types, non-finite numbers,
    /// excessive nesting, or non-container roots when `fragmentsAllowed` is false.
    static func jsonUTF8Bytes(
        foundation object: Any,
        sortedKeys: Bool = false,
        escapeLineSeparators: Bool = false,
        fragmentsAllowed: Bool = true
    ) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256)
        let runtimeType = type(of: object)
        if runtimeType == [String: Any].self, let dict = object as? [String: Any] {
            guard appendDict(dict, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: 0) else { return nil }
            return bytes
        }
        if runtimeType == [[String: Any]].self, let list = object as? [[String: Any]] {
            guard appendDictArray(list, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: 0) else { return nil }
            return bytes
        }
        if runtimeType == [Any].self, let array = object as? [Any] {
            guard appendArray(array, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: 0) else { return nil }
            return bytes
        }
        var root: Any = object
        while let box = root as? any OptionalAnyBox {
            guard let unwrapped = box.unwrappedAny else { return fragmentsAllowed ? nullBytes : nil }
            root = unwrapped
        }
        if !fragmentsAllowed {
            guard root is [String: Any] || root is [Any] else { return nil }
        }
        guard appendFoundation(root, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: 0) else { return nil }
        return bytes
    }

    /// Serializes a JSON-compatible Foundation object graph into UTF-8 `Data`.
    static func jsonData(foundation object: Any, sortedKeys: Bool = false, fragmentsAllowed: Bool = true) -> Data? {
        jsonUTF8Bytes(foundation: object, sortedKeys: sortedKeys, fragmentsAllowed: fragmentsAllowed).map { Data($0) }
    }

    /// Serializes a JSON-compatible Foundation object graph into a UTF-8 JSON `String`.
    static func jsonString(
        foundation object: Any,
        sortedKeys: Bool = false,
        escapeLineSeparators: Bool = false,
        fragmentsAllowed: Bool = true
    ) -> String? {
        jsonUTF8Bytes(
            foundation: object,
            sortedKeys: sortedKeys,
            escapeLineSeparators: escapeLineSeparators,
            fragmentsAllowed: fragmentsAllowed
        ).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func appendInt64(_ value: Int64, to bytes: inout [UInt8]) {
        if value == 0 { bytes.append(0x30); return }
        let magnitude: UInt64
        if value < 0 {
            bytes.append(0x2D)
            magnitude = UInt64(bitPattern: 0 &- value)
        } else {
            magnitude = UInt64(bitPattern: value)
        }
        appendUInt64(magnitude, to: &bytes)
    }

    private static func appendUInt64(_ value: UInt64, to bytes: inout [UInt8]) {
        if value < 10 { bytes.append(0x30 &+ UInt8(value)); return }
        var n = value
        var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        var count = 0
        withUnsafeMutableBytes(of: &buf) { raw in
            while n > 0 {
                let (q, r) = n.quotientAndRemainder(dividingBy: 10)
                raw[count] = 0x30 &+ UInt8(r)
                count += 1
                n = q
            }
            while count > 0 {
                count -= 1
                bytes.append(raw[count])
            }
        }
    }

    private static func appendFiniteDouble(_ value: Double, to bytes: inout [UInt8]) -> Bool {
        guard value.isFinite else { return false }
        if value.rounded() == value, abs(value) < 1e15, let int = Int64(exactly: value) {
            appendInt64(int, to: &bytes)
        } else {
            bytes.append(contentsOf: String(value).utf8)
        }
        return true
    }

    private static func appendDict(
        _ dict: [String: Any],
        to bytes: inout [UInt8],
        sortedKeys: Bool,
        escapeLineSeparators: Bool,
        depth: Int
    ) -> Bool {
        guard depth < 64 else { return false }
        bytes.append(0x7B)
        var first = true
        if sortedKeys {
            for (k, v) in dict.sorted(by: { $0.key < $1.key }) {
                if !first { bytes.append(0x2C) }
                first = false
                appendJSONString(k, to: &bytes, escapeLineSeparators: escapeLineSeparators)
                bytes.append(0x3A)
                guard appendFoundation(v, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth + 1) else { return false }
            }
        } else {
            for (k, v) in dict {
                if !first { bytes.append(0x2C) }
                first = false
                appendJSONString(k, to: &bytes, escapeLineSeparators: escapeLineSeparators)
                bytes.append(0x3A)
                guard appendFoundation(v, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth + 1) else { return false }
            }
        }
        bytes.append(0x7D)
        return true
    }

    private static func appendDictArray(
        _ list: [[String: Any]],
        to bytes: inout [UInt8],
        sortedKeys: Bool,
        escapeLineSeparators: Bool,
        depth: Int
    ) -> Bool {
        guard depth < 64 else { return false }
        bytes.append(0x5B)
        var first = true
        for item in list {
            if !first { bytes.append(0x2C) }
            first = false
            guard appendDict(item, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth + 1) else { return false }
        }
        bytes.append(0x5D)
        return true
    }

    private static func appendArray(
        _ array: [Any],
        to bytes: inout [UInt8],
        sortedKeys: Bool,
        escapeLineSeparators: Bool,
        depth: Int
    ) -> Bool {
        guard depth < 64 else { return false }
        bytes.append(0x5B)
        var first = true
        for element in array {
            if !first { bytes.append(0x2C) }
            first = false
            guard appendFoundation(element, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth + 1) else { return false }
        }
        bytes.append(0x5D)
        return true
    }

    private static func appendFoundation(
        _ value: Any,
        to bytes: inout [UInt8],
        sortedKeys: Bool,
        escapeLineSeparators: Bool,
        depth: Int
    ) -> Bool {
        guard depth < 64 else { return false }
        let runtimeType = type(of: value)
        if runtimeType == String.self, let s = value as? String { appendJSONString(s, to: &bytes, escapeLineSeparators: escapeLineSeparators); return true }
        if runtimeType == Int.self, let n = value as? Int { appendInt64(Int64(n), to: &bytes); return true }
        if runtimeType == Bool.self, let b = value as? Bool { bytes.append(contentsOf: b ? trueBytes : falseBytes); return true }
        if runtimeType == Double.self, let d = value as? Double { return appendFiniteDouble(d, to: &bytes) }
        if runtimeType == [String: Any].self, let dict = value as? [String: Any] {
            return appendDict(dict, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        if runtimeType == [Any].self, let array = value as? [Any] {
            return appendArray(array, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        if runtimeType == [[String: Any]].self, let list = value as? [[String: Any]] {
            return appendDictArray(list, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        if runtimeType == [String].self, let strings = value as? [String] {
            bytes.append(0x5B)
            var first = true
            for s in strings {
                if !first { bytes.append(0x2C) }
                first = false
                appendJSONString(s, to: &bytes, escapeLineSeparators: escapeLineSeparators)
            }
            bytes.append(0x5D)
            return true
        }
        if runtimeType == NSNull.self { bytes.append(contentsOf: nullBytes); return true }
        return appendFoundationSlow(value, runtimeType: runtimeType, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
    }

    @inline(never)
    private static func appendFoundationSlow(
        _ value: Any,
        runtimeType: Any.Type,
        to bytes: inout [UInt8],
        sortedKeys: Bool,
        escapeLineSeparators: Bool,
        depth: Int
    ) -> Bool {
        if let box = value as? any OptionalAnyBox {
            guard let unwrapped = box.unwrappedAny else { bytes.append(contentsOf: nullBytes); return true }
            return appendFoundation(unwrapped, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        if value is NSNull { bytes.append(contentsOf: nullBytes); return true }
        if runtimeType == Int64.self, let n = value as? Int64 { appendInt64(n, to: &bytes); return true }
        if runtimeType == UInt64.self, let n = value as? UInt64 { appendUInt64(n, to: &bytes); return true }
        if runtimeType == Float.self, let f = value as? Float { return appendFiniteDouble(Double(f), to: &bytes) }
        if runtimeType == Int32.self, let n = value as? Int32 { appendInt64(Int64(n), to: &bytes); return true }
        if runtimeType == UInt32.self, let n = value as? UInt32 { appendUInt64(UInt64(n), to: &bytes); return true }
        if runtimeType == UInt.self, let n = value as? UInt { appendUInt64(UInt64(n), to: &bytes); return true }
        if runtimeType == Int16.self, let n = value as? Int16 { appendInt64(Int64(n), to: &bytes); return true }
        if runtimeType == UInt16.self, let n = value as? UInt16 { appendUInt64(UInt64(n), to: &bytes); return true }
        if runtimeType == Int8.self, let n = value as? Int8 { appendInt64(Int64(n), to: &bytes); return true }
        if runtimeType == UInt8.self, let n = value as? UInt8 { appendUInt64(UInt64(n), to: &bytes); return true }
        if let s = value as? String { appendJSONString(s, to: &bytes, escapeLineSeparators: escapeLineSeparators); return true }
        if let number = value as? NSNumber {
            #if canImport(Darwin)
            if CFGetTypeID(number) == CFBooleanGetTypeID() { bytes.append(contentsOf: number.boolValue ? trueBytes : falseBytes); return true }
            if CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number) {
                if number.objCType.pointee == 81 { appendUInt64(number.uint64Value, to: &bytes) } else { appendInt64(number.int64Value, to: &bytes) }
                return true
            }
            #else
            switch number.objCType.pointee {
            case 66: // B (Bool)
                bytes.append(contentsOf: number.boolValue ? trueBytes : falseBytes); return true
            case 81, 76, 73, 83, 67: // Q, L, I, S, C (unsigned integers)
                appendUInt64(number.uint64Value, to: &bytes); return true
            case 113, 108, 105, 115, 99: // q, l, i, s, c (signed integers)
                appendInt64(number.int64Value, to: &bytes); return true
            default:
                break
            }
            #endif
            return appendFiniteDouble(number.doubleValue, to: &bytes)
        }
        if let dict = value as? [String: Any] {
            return appendDict(dict, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        if let array = value as? [Any] {
            return appendArray(array, to: &bytes, sortedKeys: sortedKeys, escapeLineSeparators: escapeLineSeparators, depth: depth)
        }
        return false
    }

    /// Returns the raw UTF-8 JSON slice of a top-level container (`[...]` or `{...}`) field named `key`
    /// in a JSON object `data` without decoding and re-encoding it; returns `nil` when absent, scalar, or malformed.
    static func rawJSONContainerField(_ key: String, in data: Data) -> String? {
        data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let n = bytes.count
            var i = 0
            skipJSONWS(bytes, &i)
            guard i < n, bytes[i] == 0x7B else { return nil }
            i += 1
            skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { return nil }
            var found: Range<Int>?
            var closed = false
            while i < n {
                skipJSONWS(bytes, &i)
                guard let name = decodeJSONKey(bytes, &i) else { return nil }
                skipJSONWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return nil }
                i += 1
                skipJSONWS(bytes, &i)
                let valStart = i
                let isContainer = i < n && (bytes[i] == 0x5B || bytes[i] == 0x7B)
                guard skipJSONValue(bytes, &i, depth: 0) else { return nil }
                if name == key { found = isContainer ? (valStart..<i) : nil }
                skipJSONWS(bytes, &i)
                guard i < n else { return nil }
                if bytes[i] == 0x7D { i += 1; closed = true; break }
                guard bytes[i] == 0x2C else { return nil }
                i += 1
            }
            skipJSONWS(bytes, &i)
            guard closed, i == n, let range = found else { return nil }
            return String(decoding: bytes[range], as: UTF8.self)
        }
    }

    private static func skipJSONWS(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) {
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
        }
    }

    private static func decodeJSONKey(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int) -> String? {
        let n = bytes.count
        guard i < n, bytes[i] == 0x22 else { return nil }
        let quoteStart = i
        i += 1
        var hasEscape = false
        while i < n {
            let b = bytes[i]
            if b == 0x22 {
                let end = i
                i += 1
                if !hasEscape { return String(decoding: bytes[(quoteStart + 1)..<end], as: UTF8.self) }
                return try? decode(String.self, from: Data(bytes[quoteStart...end]))
            }
            if b == 0x5C { hasEscape = true; i += 2; if i > n { return nil }; continue }
            if b < 0x20 { return nil }
            i += 1
        }
        return nil
    }

    private static func skipJSONValue(_ bytes: UnsafeBufferPointer<UInt8>, _ i: inout Int, depth: Int) -> Bool {
        guard depth < 64 else { return false }
        skipJSONWS(bytes, &i)
        let n = bytes.count
        guard i < n else { return false }
        switch bytes[i] {
        case 0x22:
            return decodeJSONKey(bytes, &i) != nil
        case 0x7B:
            i += 1; skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x7D { i += 1; return true }
            while i < n {
                skipJSONWS(bytes, &i)
                guard decodeJSONKey(bytes, &i) != nil else { return false }
                skipJSONWS(bytes, &i)
                guard i < n, bytes[i] == 0x3A else { return false }
                i += 1
                guard skipJSONValue(bytes, &i, depth: depth + 1) else { return false }
                skipJSONWS(bytes, &i)
                guard i < n else { return false }
                if bytes[i] == 0x7D { i += 1; return true }
                guard bytes[i] == 0x2C else { return false }
                i += 1
            }
            return false
        case 0x5B:
            i += 1; skipJSONWS(bytes, &i)
            if i < n, bytes[i] == 0x5D { i += 1; return true }
            while i < n {
                guard skipJSONValue(bytes, &i, depth: depth + 1) else { return false }
                skipJSONWS(bytes, &i)
                guard i < n else { return false }
                if bytes[i] == 0x5D { i += 1; return true }
                guard bytes[i] == 0x2C else { return false }
                i += 1
            }
            return false
        case 0x74:
            guard i + 4 <= n, bytes[i + 1] == 0x72, bytes[i + 2] == 0x75, bytes[i + 3] == 0x65 else { return false }
            i += 4; return true
        case 0x66:
            guard i + 5 <= n, bytes[i + 1] == 0x61, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x73, bytes[i + 4] == 0x65 else { return false }
            i += 5; return true
        case 0x6E:
            guard i + 4 <= n, bytes[i + 1] == 0x75, bytes[i + 2] == 0x6C, bytes[i + 3] == 0x6C else { return false }
            i += 4; return true
        default:
            let start = i
            if bytes[i] == 0x2D { i += 1 }
            guard i < n else { return false }
            if bytes[i] == 0x30 { i += 1 } else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            } else { return false }
            if i < n, bytes[i] == 0x2E {
                i += 1; let frac = i
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
                guard i > frac else { return false }
            }
            if i < n, bytes[i] == 0x65 || bytes[i] == 0x45 {
                i += 1
                if i < n, bytes[i] == 0x2B || bytes[i] == 0x2D { i += 1 }
                let exp = i
                while i < n && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
                guard i > exp else { return false }
            }
            return i > start
        }
    }
}
