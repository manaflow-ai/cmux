internal import CCmuxLayoutReducerFFI
public import Foundation

/// The native store's reply readers, answered by the app's Rust library (cmux-tui/crates/cmux-app-store-wire,
/// ops `app_store_*`, with their tests) over the app FFI's JSON channel (`cmux_layout_reducer_json`).
/// Swift sends one raw reply and decodes the rows Rust returns (camelCase keys, dates in milliseconds).
nonisolated enum AppStoreRules {
    /// Calls `operation` with `reply`; nil when the library does not answer or its answer does not decode.
    static func read<Rows: Decodable>(_ operation: String, _ reply: AppJSON, as type: Rows.Type) -> Rows? {
        guard let request = try? JSONEncoder().encode(reply), let answer = call(operation, request) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(Rows.self, from: answer)
    }

    private static func call(_ operation: String, _ request: Data) -> Data? {
        var capacity = 4096
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity)
            var length = 0
            let code: Int32 = request.withUnsafeBytes { bytes in
                operation.withCString { op in
                    output.withUnsafeMutableBytes { out in
                        cmux_layout_reducer_json(bytes.bindMemory(to: UInt8.self).baseAddress, request.count, op,
                                                 out.bindMemory(to: UInt8.self).baseAddress, out.count, &length)
                    }
                }
            }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, length > capacity { capacity = length; continue }
            guard code == CMUX_LAYOUT_REDUCER_OK, length <= capacity else { return nil }
            return Data(output.prefix(length))
        }
        return nil
    }
}
