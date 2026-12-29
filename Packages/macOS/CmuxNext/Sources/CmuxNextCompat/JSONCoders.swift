#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
public import Foundation

/// Thread-local cached `JSONEncoder` and `JSONDecoder` instances for hot IPC, FFI, and model paths.
///
/// Each `JSONEncoder`/`JSONDecoder` holds only immutable configuration once initialized; `encode`
/// and `decode` create transient per-call state internally. Caching one storage object per pthread
/// via `pthread_getspecific` (released on thread exit) avoids per-call class allocations and option
/// setup while staying free of cross-thread sharing under Swift 6 strict concurrency and avoiding
/// `Thread.current.threadDictionary` Objective-C bridging overhead.
public nonisolated struct JSONCoders {
    public nonisolated init() {}
    private final class Storage {
        private static func makeEncoder(
            _ formatting: JSONEncoder.OutputFormatting = [],
            keys: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys,
            dates: JSONEncoder.DateEncodingStrategy = .deferredToDate,
            nonConformingFloats: JSONEncoder.NonConformingFloatEncodingStrategy = .throw
        ) -> JSONEncoder {
            let e = JSONEncoder()
            e.outputFormatting = formatting
            e.keyEncodingStrategy = keys
            e.dateEncodingStrategy = dates
            e.nonConformingFloatEncodingStrategy = nonConformingFloats
            return e
        }

        let defaultEncoder = JSONEncoder()
        let sortedEncoder = Storage.makeEncoder([.sortedKeys])
        let withoutEscapingSlashesEncoder = Storage.makeEncoder([.withoutEscapingSlashes])
        let sortedWithoutEscapingSlashesEncoder = Storage.makeEncoder([.sortedKeys, .withoutEscapingSlashes])
        let snakeSortedWithoutEscapingSlashesEncoder = Storage.makeEncoder([.sortedKeys, .withoutEscapingSlashes], keys: .convertToSnakeCase)
        let snakeCaseEncoder = Storage.makeEncoder(keys: .convertToSnakeCase)
        let iso8601Encoder = Storage.makeEncoder(dates: .iso8601)
        let iso8601SortedEncoder = Storage.makeEncoder([.sortedKeys], dates: .iso8601)
        private static func makeDecoder(
            keys: JSONDecoder.KeyDecodingStrategy = .useDefaultKeys,
            dates: JSONDecoder.DateDecodingStrategy = .deferredToDate
        ) -> JSONDecoder {
            let d = JSONDecoder()
            d.keyDecodingStrategy = keys
            d.dateDecodingStrategy = dates
            return d
        }

        let prettySortedEncoder = Storage.makeEncoder([.sortedKeys, .prettyPrinted])
        let prettySortedWithoutEscapingSlashesEncoder = Storage.makeEncoder([.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        let iso8601PrettySortedEncoder = Storage.makeEncoder([.sortedKeys, .prettyPrinted], dates: .iso8601)
        let secondsSince1970Encoder = Storage.makeEncoder(dates: .secondsSince1970)
        let secondsSince1970SortedEncoder = Storage.makeEncoder([.sortedKeys], dates: .secondsSince1970)
        let millisecondsSince1970Encoder = Storage.makeEncoder(dates: .millisecondsSince1970)
        let millisecondsSince1970SortedEncoder = Storage.makeEncoder([.sortedKeys], dates: .millisecondsSince1970)
        let sortedNonConformingFloatsEncoder = Storage.makeEncoder(
            [.sortedKeys], nonConformingFloats: .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"))
        let defaultDecoder = JSONDecoder()
        let iso8601Decoder = Storage.makeDecoder(dates: .iso8601)
        let snakeCaseDecoder = Storage.makeDecoder(keys: .convertFromSnakeCase)
        let secondsSince1970Decoder = Storage.makeDecoder(dates: .secondsSince1970)
        let millisecondsSince1970Decoder = Storage.makeDecoder(dates: .millisecondsSince1970)
    }

    private static let tlsKey: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { raw in
            #if canImport(Darwin)
            Unmanaged<Storage>.fromOpaque(raw).release()
            #else
            if let raw { Unmanaged<Storage>.fromOpaque(raw).release() }
            #endif
        }
        return status == 0 ? key : nil
    }()

    @inline(__always)
    private static func storage() -> Storage {
        guard let key = tlsKey else { return Storage() }
        if let raw = pthread_getspecific(key) { return Unmanaged<Storage>.fromOpaque(raw).takeUnretainedValue() }
        let created = Storage()
        if pthread_setspecific(key, Unmanaged.passRetained(created).toOpaque()) != 0 {
            Unmanaged.passUnretained(created).release()
        }
        return created
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data { try storage().defaultEncoder.encode(value) }
    public static func encodeSorted<T: Encodable>(_ value: T) throws -> Data { try storage().sortedEncoder.encode(value) }
    public static func encodeWithoutEscapingSlashes<T: Encodable>(_ value: T) throws -> Data { try storage().withoutEscapingSlashesEncoder.encode(value) }
    public static func encodeSortedWithoutEscapingSlashes<T: Encodable>(_ value: T) throws -> Data { try storage().sortedWithoutEscapingSlashesEncoder.encode(value) }
    public static func encodeSnakeSortedWithoutEscapingSlashes<T: Encodable>(_ value: T) throws -> Data { try storage().snakeSortedWithoutEscapingSlashesEncoder.encode(value) }
    public static func encodeSnakeCase<T: Encodable>(_ value: T) throws -> Data { try storage().snakeCaseEncoder.encode(value) }
    public static func encodeISO8601<T: Encodable>(_ value: T) throws -> Data { try storage().iso8601Encoder.encode(value) }
    public static func encodeISO8601Sorted<T: Encodable>(_ value: T) throws -> Data { try storage().iso8601SortedEncoder.encode(value) }
    public static func encodePrettySorted<T: Encodable>(_ value: T) throws -> Data { try storage().prettySortedEncoder.encode(value) }
    public static func encodePrettySortedWithoutEscapingSlashes<T: Encodable>(_ value: T) throws -> Data { try storage().prettySortedWithoutEscapingSlashesEncoder.encode(value) }
    public static func encodeISO8601PrettySorted<T: Encodable>(_ value: T) throws -> Data { try storage().iso8601PrettySortedEncoder.encode(value) }
    public static func encodeSecondsSince1970<T: Encodable>(_ value: T) throws -> Data { try storage().secondsSince1970Encoder.encode(value) }
    public static func encodeSecondsSince1970Sorted<T: Encodable>(_ value: T) throws -> Data { try storage().secondsSince1970SortedEncoder.encode(value) }
    public static func encodeMillisecondsSince1970<T: Encodable>(_ value: T) throws -> Data { try storage().millisecondsSince1970Encoder.encode(value) }
    public static func encodeMillisecondsSince1970Sorted<T: Encodable>(_ value: T) throws -> Data { try storage().millisecondsSince1970SortedEncoder.encode(value) }
    public static func encodeSortedNonConformingFloats<T: Encodable>(_ value: T) throws -> Data { try storage().sortedNonConformingFloatsEncoder.encode(value) }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().defaultDecoder.decode(type, from: data) }
    public static func decodeISO8601<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().iso8601Decoder.decode(type, from: data) }
    public static func decodeSnakeCase<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().snakeCaseDecoder.decode(type, from: data) }
    public static func decodeSecondsSince1970<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().secondsSince1970Decoder.decode(type, from: data) }
    public static func decodeMillisecondsSince1970<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().millisecondsSince1970Decoder.decode(type, from: data) }

    /// Runs `body` with this thread's cached default `JSONDecoder`. Callers must not mutate the
    /// decoder or escape it across threads.
    public static func withDefaultDecoder<R>(_ body: (JSONDecoder) throws -> R) rethrows -> R { try body(storage().defaultDecoder) }

    /// Appends `string` as an RFC 8259 quoted JSON string (UTF-8 bytes) to `bytes`.
    /// When `escapeLineSeparators` is true, U+2028 and U+2029 are also escaped so the result is safe
    /// to embed inside an evaluated JavaScript string literal.
    public static func appendJSONString(_ string: String, to bytes: inout [UInt8], escapeLineSeparators: Bool = false) {
        bytes.append(0x22)
        let hex: StaticString = "0123456789abcdef"
        var copy = string
        copy.withUTF8 { utf8 in
            for b in utf8 {
                if b < 0x20 || b == 0x22 || b == 0x5C || (escapeLineSeparators && b == 0xE2) {
                    var index = 0
                    let count = utf8.count
                    while index < count {
                        let c = utf8[index]
                        switch c {
                        case 0x22: bytes.append(0x5C); bytes.append(0x22)
                        case 0x5C: bytes.append(0x5C); bytes.append(0x5C)
                        case 0x08: bytes.append(0x5C); bytes.append(0x62)
                        case 0x09: bytes.append(0x5C); bytes.append(0x74)
                        case 0x0A: bytes.append(0x5C); bytes.append(0x6E)
                        case 0x0C: bytes.append(0x5C); bytes.append(0x66)
                        case 0x0D: bytes.append(0x5C); bytes.append(0x72)
                        case 0x00..<0x20:
                            bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30])
                            hex.withUTF8Buffer { h in
                                bytes.append(h[Int(c >> 4)])
                                bytes.append(h[Int(c & 0x0F)])
                            }
                        case 0xE2 where escapeLineSeparators && index + 2 < count
                            && utf8[index + 1] == 0x80 && (utf8[index + 2] == 0xA8 || utf8[index + 2] == 0xA9):
                            bytes.append(contentsOf: [0x5C, 0x75, 0x32, 0x30, 0x32, utf8[index + 2] == 0xA8 ? 0x38 : 0x39])
                            index += 2
                        default:
                            bytes.append(c)
                        }
                        index += 1
                    }
                    return
                }
            }
            bytes.append(contentsOf: utf8)
        }
        bytes.append(0x22)
    }

    /// Returns `string` as an RFC 8259 quoted JSON string (optionally escaping U+2028/U+2029 for JS).
    public static func jsonString(_ string: String, escapeLineSeparators: Bool = false) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf8.count + 2)
        appendJSONString(string, to: &bytes, escapeLineSeparators: escapeLineSeparators)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Encodes a `[String: String]` dictionary directly into a JSON object string (UTF-8).
    public static func jsonObjectString(
        _ entries: [String: String],
        sortedKeys: Bool = false,
        escapeLineSeparators: Bool = false
    ) -> String {
        var bytes: [UInt8] = [0x7B]
        bytes.reserveCapacity(entries.count * 32 + 2)
        var first = true
        if sortedKeys {
            for (key, value) in entries.sorted(by: { $0.key < $1.key }) {
                if !first { bytes.append(0x2C) }
                first = false
                appendJSONString(key, to: &bytes, escapeLineSeparators: escapeLineSeparators)
                bytes.append(0x3A)
                appendJSONString(value, to: &bytes, escapeLineSeparators: escapeLineSeparators)
            }
        } else {
            for (key, value) in entries {
                if !first { bytes.append(0x2C) }
                first = false
                appendJSONString(key, to: &bytes, escapeLineSeparators: escapeLineSeparators)
                bytes.append(0x3A)
                appendJSONString(value, to: &bytes, escapeLineSeparators: escapeLineSeparators)
            }
        }
        bytes.append(0x7D)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Decodes a UTF-8 JSON object off the caller's actor, preserving exact Foundation types (`sending`).
    @concurrent public static func decodeObjectOffMain(_ data: Data) async -> sending [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    @concurrent public static func decodeOffMain<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T { try storage().defaultDecoder.decode(type, from: data) }
}
