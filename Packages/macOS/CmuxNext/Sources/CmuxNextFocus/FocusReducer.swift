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

    /// The first output buffer: a reply that does not fit returns ERR_BUFFER
    /// with the needed length, and the call runs once more with that size.
    private static let initialCapacity = 4 * 1024

    public static func call<Request: Encodable, Response: Decodable>(_ operation: String, _ request: Request,
                                                             as: Response.Type) -> Response? {
        guard let data = try? FocusJSONCoders.encode(request), let reply = call(operation, json: data) else { return nil }
        return try? FocusJSONCoders.decode(Response.self, from: reply)
    }

    /// One call with the request's JSON bytes as they are; the reply's JSON
    /// bytes, or nil when the operation refused the request.
    private static func call(_ operation: String, json data: Data) -> Data? {
        var capacity = initialCapacity
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity)
            var outputLength = 0
            // The output buffer's own count, not `output.count`: reading
            // `output` inside its mutable-bytes closure is an overlapping access.
            let code: Int32 = data.withUnsafeBytes { requestBytes in
                operation.withCString { operationCString in
                    output.withUnsafeMutableBytes { outputBytes in
                        cmux_layout_reducer_json(requestBytes.bindMemory(to: UInt8.self).baseAddress, data.count, operationCString,
                                                 outputBytes.bindMemory(to: UInt8.self).baseAddress, outputBytes.count, &outputLength)
                    }
                }
            }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, outputLength > capacity {
                capacity = outputLength
                continue
            }
            guard code == CMUX_LAYOUT_REDUCER_OK, outputLength <= capacity else { return nil }
            return Data(output.prefix(outputLength))
        }
        return nil
    }
}


/// Thread-local cached `JSONEncoder` and `JSONDecoder` for `CmuxNextFocus` without adding a
/// cross-module dependency edge.
nonisolated enum FocusJSONCoders {
    private final class Storage {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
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

    static func encode<T: Encodable>(_ value: T) throws -> Data { try storage().encoder.encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try storage().decoder.decode(type, from: data) }
}
