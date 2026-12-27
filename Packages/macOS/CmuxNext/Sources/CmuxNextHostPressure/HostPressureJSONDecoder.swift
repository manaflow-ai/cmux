#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Thread-local cached `JSONDecoder` for `CmuxNextHostPressure` without adding a module edge.
enum HostPressureJSONDecoder {
    private static let tlsKey: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { raw in
            #if canImport(Darwin)
            Unmanaged<JSONDecoder>.fromOpaque(raw).release()
            #else
            if let raw { Unmanaged<JSONDecoder>.fromOpaque(raw).release() }
            #endif
        }
        return status == 0 ? key : nil
    }()

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let key = tlsKey else { return try JSONDecoder().decode(type, from: data) }
        let decoder: JSONDecoder
        if let raw = pthread_getspecific(key) {
            decoder = Unmanaged<JSONDecoder>.fromOpaque(raw).takeUnretainedValue()
        } else {
            decoder = JSONDecoder()
            if pthread_setspecific(key, Unmanaged.passRetained(decoder).toOpaque()) != 0 {
                Unmanaged.passUnretained(decoder).release()
            }
        }
        return try decoder.decode(type, from: data)
    }
}
