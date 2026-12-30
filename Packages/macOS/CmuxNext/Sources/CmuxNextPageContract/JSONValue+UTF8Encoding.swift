#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
public import Foundation

public extension JSONValue {
    private static let nullBytes: [UInt8] = Array("null".utf8)
    private static let trueBytes: [UInt8] = Array("true".utf8)
    private static let falseBytes: [UInt8] = Array("false".utf8)

    /// Returns true iff this value's compact UTF-8 JSON encoding is at most `maxBytes` bytes,
    /// with zero buffer allocation, zero dictionary key sorting, and early exit once exceeded.
    nonisolated func fitsCompactUTF8(maxBytes: Int) -> Bool {
        guard maxBytes >= 0 else { return false }
        var remaining = maxBytes
        return consumeCompactUTF8Budget(&remaining)
    }

    private nonisolated func consumeCompactUTF8Budget(_ remaining: inout Int) -> Bool {
        switch self {
        case .null:
            remaining -= 4
            return remaining >= 0
        case .bool(let value):
            remaining -= value ? 4 : 5
            return remaining >= 0
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) < 1e15, let exact = Int64(exactly: value) {
                remaining -= Self.int64UTF8ByteCount(exact)
            } else {
                remaining -= String(value).utf8.count
            }
            return remaining >= 0
        case .string(let value):
            return Self.consumeQuotedUTF8Budget(value, remaining: &remaining)
        case .array(let items):
            remaining -= items.isEmpty ? 2 : (items.count + 1) // "[" + "]" + (count - 1) commas
            if remaining < 0 { return false }
            for item in items {
                if !item.consumeCompactUTF8Budget(&remaining) { return false }
            }
            return true
        case .object(let members):
            // Key order does not change compact UTF-8 length, so avoid sorting keys.
            remaining -= members.isEmpty ? 2 : (2 * members.count + 1) // "{" + "}" + count colons + (count - 1) commas
            if remaining < 0 { return false }
            for (key, value) in members {
                if !Self.consumeQuotedUTF8Budget(key, remaining: &remaining) { return false }
                if !value.consumeCompactUTF8Budget(&remaining) { return false }
            }
            return true
        }
    }

    private nonisolated static func int64UTF8ByteCount(_ value: Int64) -> Int {
        if value == 0 { return 1 }
        var count = 0
        var magnitude: UInt64
        if value < 0 {
            count = 1
            magnitude = UInt64(bitPattern: 0 &- value)
        } else {
            magnitude = UInt64(bitPattern: value)
        }
        while magnitude > 0 {
            magnitude /= 10
            count += 1
        }
        return count
    }

    private nonisolated static func consumeQuotedUTF8Budget(_ string: String, remaining: inout Int) -> Bool {
        var copy = string
        return copy.withUTF8 { utf8 in
            var needed = utf8.count + 2
            if needed > remaining {
                remaining -= needed
                return false
            }
            for b in utf8 {
                if b < 0x20 || b == 0x22 || b == 0x5C {
                    if b == 0x22 || b == 0x5C || b == 0x08 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D {
                        needed += 1
                    } else {
                        needed += 5
                    }
                    if needed > remaining {
                        remaining -= needed
                        return false
                    }
                }
            }
            remaining -= needed
            return remaining >= 0
        }
    }

    /// Encodes this value directly into compact UTF-8 JSON bytes in a single buffer.
    nonisolated func utf8JSONData(sortedKeys: Bool = true) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        appendUTF8JSON(to: &bytes, sortedKeys: sortedKeys)
        return Data(bytes)
    }

    private nonisolated func appendUTF8JSON(to bytes: inout [UInt8], sortedKeys: Bool) {
        switch self {
        case .null:
            bytes.append(contentsOf: Self.nullBytes)
        case .bool(let value):
            bytes.append(contentsOf: value ? Self.trueBytes : Self.falseBytes)
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) < 1e15, let exact = Int64(exactly: value) {
                Self.appendInt64(exact, to: &bytes)
            } else {
                bytes.append(contentsOf: String(value).utf8)
            }
        case .string(let value):
            Self.appendQuotedUTF8(value, to: &bytes)
        case .array(let items):
            bytes.append(0x5B)
            var first = true
            for item in items {
                if !first { bytes.append(0x2C) }
                first = false
                item.appendUTF8JSON(to: &bytes, sortedKeys: sortedKeys)
            }
            bytes.append(0x5D)
        case .object(let members):
            bytes.append(0x7B)
            var first = true
            if sortedKeys {
                for (key, value) in members.sorted(by: { $0.key < $1.key }) {
                    if !first { bytes.append(0x2C) }
                    first = false
                    Self.appendQuotedUTF8(key, to: &bytes)
                    bytes.append(0x3A)
                    value.appendUTF8JSON(to: &bytes, sortedKeys: true)
                }
            } else {
                for (key, value) in members {
                    if !first { bytes.append(0x2C) }
                    first = false
                    Self.appendQuotedUTF8(key, to: &bytes)
                    bytes.append(0x3A)
                    value.appendUTF8JSON(to: &bytes, sortedKeys: false)
                }
            }
            bytes.append(0x7D)
        }
    }

    private nonisolated static func appendInt64(_ value: Int64, to bytes: inout [UInt8]) {
        if value == 0 { bytes.append(0x30); return }
        var magnitude: UInt64
        if value < 0 {
            bytes.append(0x2D)
            magnitude = UInt64(bitPattern: 0 &- value)
        } else {
            magnitude = UInt64(bitPattern: value)
        }
        if magnitude < 10 { bytes.append(0x30 &+ UInt8(magnitude)); return }
        var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        var count = 0
        withUnsafeMutableBytes(of: &buf) { raw in
            while magnitude > 0 {
                let (q, r) = magnitude.quotientAndRemainder(dividingBy: 10)
                raw[count] = 0x30 &+ UInt8(r)
                count += 1
                magnitude = q
            }
            while count > 0 {
                count -= 1
                bytes.append(raw[count])
            }
        }
    }

    private nonisolated static func appendQuotedUTF8(_ string: String, to bytes: inout [UInt8]) {
        bytes.append(0x22)
        let hex: StaticString = "0123456789abcdef"
        var copy = string
        copy.withUTF8 { utf8 in
            var spanStart = 0
            let count = utf8.count
            for i in 0..<count {
                let c = utf8[i]
                if c < 0x20 || c == 0x22 || c == 0x5C {
                    if spanStart < i {
                        bytes.append(contentsOf: utf8[spanStart..<i])
                    }
                    switch c {
                    case 0x22: bytes.append(0x5C); bytes.append(0x22)
                    case 0x5C: bytes.append(0x5C); bytes.append(0x5C)
                    case 0x08: bytes.append(0x5C); bytes.append(0x62)
                    case 0x09: bytes.append(0x5C); bytes.append(0x74)
                    case 0x0A: bytes.append(0x5C); bytes.append(0x6E)
                    case 0x0C: bytes.append(0x5C); bytes.append(0x66)
                    case 0x0D: bytes.append(0x5C); bytes.append(0x72)
                    default:
                        bytes.append(0x5C); bytes.append(0x75); bytes.append(0x30); bytes.append(0x30)
                        hex.withUTF8Buffer { h in
                            bytes.append(h[Int(c >> 4)])
                            bytes.append(h[Int(c & 0x0F)])
                        }
                    }
                    spanStart = i + 1
                }
            }
            if spanStart < count {
                bytes.append(contentsOf: utf8[spanStart..<count])
            }
        }
        bytes.append(0x22)
    }

    private final class ThreadEncoder {
        let encoder = JSONEncoder()
    }

    private nonisolated static let encoderTLSKey: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { raw in
            #if canImport(Darwin)
            Unmanaged<ThreadEncoder>.fromOpaque(raw).release()
            #else
            if let raw { Unmanaged<ThreadEncoder>.fromOpaque(raw).release() }
            #endif
        }
        return status == 0 ? key : nil
    }()

    /// Encodes a `Sendable` `Encodable` value into a `JSONValue` off the caller's actor (or `.null` on error).
    @concurrent
    nonisolated static func encodeOffMain<T: Encodable & Sendable>(_ value: T) async -> JSONValue {
        (try? parse(Self.threadLocalEncoder().encode(value))) ?? .null
    }

    private nonisolated static func threadLocalEncoder() -> JSONEncoder {
        guard let key = encoderTLSKey else { return JSONEncoder() }
        if let raw = pthread_getspecific(key) {
            return Unmanaged<ThreadEncoder>.fromOpaque(raw).takeUnretainedValue().encoder
        }
        let created = ThreadEncoder()
        if pthread_setspecific(key, Unmanaged.passRetained(created).toOpaque()) != 0 {
            Unmanaged.passUnretained(created).release()
        }
        return created.encoder
    }
}
