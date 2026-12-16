import CmuxNextSettings
import Foundation

/// A large page reply stays a value up to the encoder. Quoting the entire reply as one
/// Runtime.evaluate expression made Foundation request 2,161,705,454 bytes of scratch
/// space for a 180,142,116-unit string, past Chromium's single-allocation limit.
@MainActor
struct ChromiumPageReply {
    let value: JSONValue
    let gate: PageScriptPipeline.Gate?

    /// Leave room below V8's string length limit for the joined JSON, including escapes.
    nonisolated static let maximumBytes = 256 << 20

    @concurrent
    nonisolated static func encode(_ value: JSONValue, limit: Int = maximumBytes) async throws -> Data {
        let tooLarge = PageError(code: "cmux.protocol.too_large", message: "The reply is too large to send.")
        // Reject oversized graphs before allocating an output buffer. Escaping can make the
        // encoded form larger, so check the actual bytes as well.
        guard value.fits(PageScriptBudget(nodes: 2_000_000, stringBytes: limit)) else { throw tooLarge }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= limit else { throw tooLarge }
        return data
    }

    /// A scalar may cross the limit. Cut before it, even inside a long combining sequence.
    @concurrent
    private nonisolated static func part(_ data: Data, from start: Int) async -> (String, Int) {
        var end = min(start + ChromiumPageHostBridge.maximumBatchBytes, data.endIndex)
        while end < data.endIndex, data[end] & 0xc0 == 0x80 { end -= 1 }
        return (String(decoding: data[start..<end], as: UTF8.self), end)
    }

    /// A fixed function keeps the data out of V8's script cache. Only one piece is in flight,
    /// in the execution context that asked. A failed call settles and releases its partial reply.
    static func send(_ value: JSONValue, seq: Int, id: UInt64, context: Int, page: any PageChromiumPage,
                     current: () -> Bool) async {
        guard current() else { return }
        do {
            let data = try await encode(value)
            let function = "function(seq, text, last) { globalThis.\(ChromiumPageHostBridge.resolveName)?.(seq, text, last); }"
            var start = data.startIndex
            while start < data.endIndex {
                let (text, end) = await part(data, from: start)
                guard current() else { return }
                let arguments: [[String: any Sendable]] = [["value": seq], ["value": text], ["value": end == data.endIndex]]
                let result = try await page.devTools("Runtime.callFunctionOn", params: [
                    "functionDeclaration": function, "executionContextId": context, "arguments": arguments, "silent": true,
                ])
                guard let answer = ChromiumPageHostWire.object(result), answer["result"] != nil,
                      answer["exceptionDetails"] == nil, answer["error"] == nil else { throw PageError.closed }
                start = end
            }
        } catch {
            guard current() else { return }
            let failure = PageRouter.error(id: id, error as? PageError ?? .unavailable("The reply could not be delivered."))
            let expression = ChromiumPageHostWire.resolveExpression(seq: seq, reply: failure.foundationObject)
            _ = try? await page.devTools("Runtime.evaluate", params: ["expression": expression, "contextId": context, "silent": true])
        }
    }
}
