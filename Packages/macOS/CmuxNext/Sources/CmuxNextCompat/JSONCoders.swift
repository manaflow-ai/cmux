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
        let secondsSince1970Encoder = Storage.makeEncoder(dates: .secondsSince1970)
        let millisecondsSince1970Encoder = Storage.makeEncoder(dates: .millisecondsSince1970)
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
    public static func encodeSecondsSince1970<T: Encodable>(_ value: T) throws -> Data { try storage().secondsSince1970Encoder.encode(value) }
    public static func encodeMillisecondsSince1970<T: Encodable>(_ value: T) throws -> Data { try storage().millisecondsSince1970Encoder.encode(value) }
    public static func encodeSortedNonConformingFloats<T: Encodable>(_ value: T) throws -> Data { try storage().sortedNonConformingFloatsEncoder.encode(value) }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().defaultDecoder.decode(type, from: data) }
    public static func decodeISO8601<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().iso8601Decoder.decode(type, from: data) }
    public static func decodeSnakeCase<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().snakeCaseDecoder.decode(type, from: data) }
    public static func decodeSecondsSince1970<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().secondsSince1970Decoder.decode(type, from: data) }
    public static func decodeMillisecondsSince1970<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().millisecondsSince1970Decoder.decode(type, from: data) }

    /// Runs `body` with this thread's cached default `JSONDecoder`. Callers must not mutate the
    /// decoder or escape it across threads.
    public static func withDefaultDecoder<R>(_ body: (JSONDecoder) throws -> R) rethrows -> R { try body(storage().defaultDecoder) }
}
