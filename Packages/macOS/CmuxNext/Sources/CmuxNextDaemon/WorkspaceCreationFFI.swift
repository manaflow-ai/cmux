internal import CCmuxLayoutReducerFFI
import CmuxNextCompat
import Foundation

/// The workspace creation rules answered by the app's Rust library (cmux-tui/crates/
/// cmux-app-workspace-creation, with its parity tests) over the app FFI's JSON channel
/// (`cmux_layout_reducer_json`, ops `workspace_creation_*`, table in that crate's `ops.rs`).
/// Swift reports the facts and applies the answer; the rules live in Rust (swift-out step B, cmux#59016).
package nonisolated struct WorkspaceCreationFFI {
    package nonisolated init() {}

    /// Calls op `workspace_creation_<name>` with `request` (camelCase, as the ops take Swift's
    /// synthesized `Codable`) and decodes its reply; nil when the library does not answer.
    package static func call<Request: Encodable, Reply: Decodable>(
        _ name: String, _ request: Request, as _: Reply.Type = Reply.self
    ) -> Reply? {
        guard let data = try? JSONCoders.encode(request),
              let reply = callData("workspace_creation_" + name, data) else { return nil }
        return try? JSONCoders.decode(Reply.self, from: reply)
    }

    /// One `cmux_layout_reducer_json` call, retried once at the size it asks for.
    private static func callData(_ operation: String, _ data: Data) -> Data? {
        var capacity = 1024
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity); var outputLength = 0
            let code: Int32 = data.withUnsafeBytes { requestBytes in
                operation.withCString { operationCString in
                    output.withUnsafeMutableBytes { outputBytes in
                        cmux_layout_reducer_json(
                            requestBytes.bindMemory(to: UInt8.self).baseAddress, data.count, operationCString,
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
