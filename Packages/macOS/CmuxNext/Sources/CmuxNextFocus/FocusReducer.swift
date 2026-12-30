#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CCmuxLayoutReducerFFI
import Foundation

/// The per-key focus rules that stay JSON calls into `cmux-focus-core`
/// (`focus_type_ahead`, `focus_child_window_key`): one call per queued key or
/// child-window key change, not per focus event. Agent cursor visibility uses
/// the typed `cmux_agent_cursor_visibility` instead (it runs per motion frame).
public nonisolated struct FocusReducer {
    public nonisolated init() {}

    /// The first output buffer: stack-allocated via `withUnsafeTemporaryAllocation`
    /// so replies up to 4 KB avoid heap allocations. A reply that does not fit
    /// returns `ERR_BUFFER` with the needed length, and the call runs once more
    /// with a heap buffer of that size.
    private static let initialCapacity = 4 * 1024

    private final class CoderStorage {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
    }

    private static let tlsKey: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { raw in
            #if canImport(Darwin)
            Unmanaged<CoderStorage>.fromOpaque(raw).release()
            #else
            if let raw { Unmanaged<CoderStorage>.fromOpaque(raw).release() }
            #endif
        }
        return status == 0 ? key : nil
    }()

    @inline(__always)
    private static func coders() -> CoderStorage {
        guard let key = tlsKey else { return CoderStorage() }
        if let raw = pthread_getspecific(key) {
            return Unmanaged<CoderStorage>.fromOpaque(raw).takeUnretainedValue()
        }
        let created = CoderStorage()
        if pthread_setspecific(key, Unmanaged.passRetained(created).toOpaque()) != 0 {
            Unmanaged.passUnretained(created).release()
        }
        return created
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try coders().encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try coders().decoder.decode(type, from: data)
    }

    public static func call<Request: Encodable, Response: Decodable>(
        _ operation: String,
        _ request: Request,
        as: Response.Type
    ) -> Response? {
        guard let data = try? encode(request), let reply = call(operation, json: data) else { return nil }
        return try? decode(Response.self, from: reply)
    }

    private static func invoke(
        _ operation: String,
        request data: Data,
        output: UnsafeMutableBufferPointer<UInt8>,
        outputLength: inout Int
    ) -> Int32 {
        data.withUnsafeBytes { requestBytes in
            operation.withCString { operationCString in
                cmux_layout_reducer_json(
                    requestBytes.bindMemory(to: UInt8.self).baseAddress,
                    data.count,
                    operationCString,
                    output.baseAddress,
                    output.count,
                    &outputLength
                )
            }
        }
    }

    /// One call with the request's JSON bytes as they are; the reply's JSON
    /// bytes, or nil when the operation refused the request.
    private static func call(_ operation: String, json data: Data) -> Data? {
        var neededCapacity = 0
        let first: Data? = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: initialCapacity) { output in
            var outputLength = 0
            let code = invoke(operation, request: data, output: output, outputLength: &outputLength)
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, outputLength > output.count {
                neededCapacity = outputLength
                return nil
            }
            guard code == CMUX_LAYOUT_REDUCER_OK, outputLength >= 0, outputLength <= output.count else { return nil }
            guard outputLength > 0, let base = output.baseAddress else { return Data() }
            return Data(bytes: base, count: outputLength)
        }
        if let first { return first }
        guard neededCapacity > initialCapacity else { return nil }
        var output = [UInt8](repeating: 0, count: neededCapacity)
        var outputLength = 0
        let code = output.withUnsafeMutableBufferPointer { buffer in
            invoke(operation, request: data, output: buffer, outputLength: &outputLength)
        }
        guard code == CMUX_LAYOUT_REDUCER_OK, outputLength >= 0, outputLength <= neededCapacity else { return nil }
        return Data(output.prefix(outputLength))
    }
}
