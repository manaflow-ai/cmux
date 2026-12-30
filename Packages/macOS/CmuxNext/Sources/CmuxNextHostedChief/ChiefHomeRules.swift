internal import CCmuxHomeFFI
internal import CmuxNextCompat
internal import Foundation

/// Why a home rules op gave no reply from `CmuxNextHostedChief`'s direct FFI wrapper.
package nonisolated struct HomeEngineRulesError: Error, Equatable, Sendable, CustomStringConvertible {
    package nonisolated enum Code: Equatable, Sendable {
        case null
        case invalidRequest
        case unknownOp
        case panic
        case status(Int32)
        case encode
        case decode

        init(status: Int32) {
            switch status {
            case CMUX_HOME_ERR_NULL: self = .null
            case CMUX_HOME_ERR_INVALID: self = .invalidRequest
            case CMUX_HOME_ERR_UNKNOWN_OP: self = .unknownOp
            case CMUX_HOME_ERR_PANIC: self = .panic
            default: self = .status(status)
            }
        }
    }

    package let op: String
    package let code: Code
    package let detail: String?

    package init(op: String, code: Code, detail: String?) {
        self.op = op
        self.code = code
        self.detail = detail
    }

    package var description: String {
        "home rules op \(op): \(code)" + (detail.map { " (\($0))" } ?? "")
    }
}

/// Direct `cmux_home_call` FFI bridge for service-layer callers (`CmuxNextHostedChief` and
/// `CmuxNextHomeEngine` via `ChiefHomeRules`) without depending on the ui-layer `CmuxNextHomeModel`.
package nonisolated struct HomeEngineRules {
    package nonisolated init() {}

    package static func call<In: Encodable, Out: Decodable>(_ op: String, _ input: In) throws -> Out {
        let request: Data
        do {
            request = try JSONCoders.encode(input)
        } catch {
            throw HomeEngineRulesError(op: op, code: .encode, detail: String(describing: error))
        }
        let reply = try callData(op, request)
        do {
            return try JSONCoders.decode(Out.self, from: reply)
        } catch {
            throw HomeEngineRulesError(op: op, code: .decode, detail: String(describing: error))
        }
    }

    package static func callJSON(_ op: String, _ json: String) throws -> String {
        let reply = try callData(op, Data(json.utf8))
        guard let text = String(data: reply, encoding: .utf8) else {
            throw HomeEngineRulesError(op: op, code: .decode, detail: "reply is not UTF-8")
        }
        return text
    }

    private static func callData(_ op: String, _ request: Data) throws -> Data {
        var out = CmuxHomeBytes(ptr: nil, len: 0)
        let status: Int32 = bridgeCall("home." + op) { op.withCString { opPointer in
            request.withUnsafeBytes { raw in
                cmux_home_call(
                    opPointer,
                    raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    raw.count,
                    &out
                )
            }
        } }
        BridgeByteMeter.record(op, sent: request.count, received: out.len)
        guard status == CMUX_HOME_OK else {
            throw HomeEngineRulesError(op: op, code: HomeEngineRulesError.Code(status: status), detail: nil)
        }
        defer { cmux_home_bytes_free(out) }
        guard let pointer = out.ptr, out.len > 0 else { return Data() }
        return Data(bytes: pointer, count: out.len)
    }
}

/// The `chief_home` area of the Rust home rules (cmux-home-rules `chief_home`).
package nonisolated struct ChiefHomeRules: Sendable {
    package init() {}

    /// Runs the cmux-home-rules op `op` (its full name) for service-layer callers.
    package static func rule<In: Encodable, Out: Decodable>(_ op: String, _ input: In) throws -> Out {
        try HomeEngineRules.call(op, input)
    }

    package func call<In: Encodable, Out: Decodable>(_ name: String, _ input: In) throws -> Out {
        try HomeEngineRules.call("chief_home." + name, input)
    }

    /// Runs `name` on `request`, a JSON object the app built (`JSONSerialization`), and answers its JSON object.
    package func call(_ name: String, object request: [String: Any]) throws -> [String: Any] {
        guard JSONSerialization.isValidJSONObject(request) else {
            throw HomeEngineRulesError(op: "chief_home." + name, code: .encode, detail: "not a JSON object")
        }
        let data = try JSONSerialization.data(withJSONObject: request, options: [.withoutEscapingSlashes])
        let reply = try HomeEngineRules.callJSON("chief_home." + name, String(decoding: data, as: UTF8.self))
        guard let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] else {
            throw HomeEngineRulesError(op: "chief_home." + name, code: .decode, detail: "not a JSON object")
        }
        return object
    }

    /// Runs `name` on `{"value": value}`, a JSON value the app decoded (`JSONSerialization`).
    package func call<Out: Decodable>(_ name: String, value: Any?) throws -> Out {
        let request: [String: Any] = ["value": value ?? NSNull()]
        guard JSONSerialization.isValidJSONObject(request) else {
            throw HomeEngineRulesError(op: "chief_home." + name, code: .encode, detail: "not a JSON value")
        }
        let data = try JSONSerialization.data(withJSONObject: request)
        let reply = try HomeEngineRules.callJSON("chief_home." + name, String(decoding: data, as: UTF8.self))
        do {
            return try JSONCoders.decode(Out.self, from: Data(reply.utf8))
        } catch {
            throw HomeEngineRulesError(op: "chief_home." + name, code: .decode, detail: String(describing: error))
        }
    }
}
