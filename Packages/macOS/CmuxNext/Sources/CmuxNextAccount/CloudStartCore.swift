import CCmuxLayoutReducerFFI
public import Foundation

/// The account rules (sign-in, teams, API errors), asked of Rust (cmux-tui/crates/cmux-cloud-start-core, with
/// their tests) over the app FFI's JSON channel (`cmux_layout_reducer_json`, ops `cloud_*`). The
/// app reads the facts (the policy, the account, the paths, the machine) and acts on the answer;
/// the rules stay in Rust (Leo, 2026-11-02: Cloud logic and its tests belong in Rust, not Swift).
public nonisolated struct CloudStartCore: Sendable {
    public init() {}

    /// One JSON call of the app FFI; nil when it does not answer.
    public func call<Request: Encodable, Reply: Decodable>(_ operation: String, _ request: Request, as: Reply.Type) -> Reply? {
        guard let data = try? JSONEncoder().encode(request), let reply = callData(operation, data) else { return nil }
        return try? JSONDecoder().decode(Reply.self, from: reply)
    }

    /// Calls the app FFI with encoded JSON, returning nil when it cannot answer.
    ///
    /// - Parameter startingCapacity: Initial output bytes; larger replies retry once with the reported size.
    public func callData(_ operation: String, _ data: Data, startingCapacity: Int = 4096) -> Data? {
        guard startingCapacity > 0 else { return nil }
        var capacity = startingCapacity
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity); var outputLength = 0
            let code: Int32 = data.withUnsafeBytes { requestBytes in operation.withCString { operationCString in output.withUnsafeMutableBytes { outputBytes in cmux_layout_reducer_json(requestBytes.bindMemory(to: UInt8.self).baseAddress, data.count, operationCString, outputBytes.bindMemory(to: UInt8.self).baseAddress, outputBytes.count, &outputLength) } } }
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
