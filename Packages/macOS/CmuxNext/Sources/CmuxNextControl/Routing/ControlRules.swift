internal import CCmuxLayoutReducerFFI
import CmuxNextSettings
import Foundation

/// The control socket's request rules, in Rust (cmux-tui/crates/cmux-control-rules, ops
/// `control_rules_*` on the app FFI's JSON channel): an `action.run` request checked against its
/// action's schema, its `caller` and `action.batch`'s `ops`. Swift words each refusal in its own
/// strings (``refusal(_:)``).
enum ControlRules {
    /// `op`'s reply; a refusal throws as `invalid_params`.
    static func call(_ operation: String, _ request: [String: JSONValue]) throws -> [String: JSONValue] {
        guard let data = try? JSONEncoder().encode(JSONValue.object(request)), let reply = raw(operation, data),
              case .object(let members)? = try? JSONDecoder().decode(JSONValue.self, from: reply) else {
            throw ControlError(code: "internal_error", message: "the control rules did not answer \(operation)")
        }
        if let error = members["error"]?.objectValue { throw refusal(error) }
        return members
    }

    private static func raw(_ operation: String, _ request: Data) -> Data? {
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

    /// A Rust refusal `{id, args, data?, op?}` as the `invalid_params` error Swift sent before the move.
    static func refusal(_ error: [String: JSONValue]) -> ControlError {
        let args = error["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        func arg(_ index: Int) -> String { index < args.count ? args[index] : "" }
        let message: String
        switch error["id"]?.stringValue ?? "" {
        case "focus_shape": message = ControlStrings.text("control.error.focusShape", "focus must be true or false")
        case "background_shape": message = ControlStrings.text("control.error.backgroundShape", "background must be true or false")
        case "args_shape": message = ControlStrings.text("control.error.argsShape", "args must be an object of name: value")
        case "no_such_argument": message = ControlStrings.format("control.error.noSuchArgument", "%1$@ has no argument '%2$@'", arg(0), arg(1))
        case "argument_given_twice":
            message = ControlStrings.format("control.error.argumentGivenTwice", "%1$@ argument '%2$@' is given twice, as '%3$@' and '%4$@'",
                                            arg(0), arg(1), arg(2), arg(3))
        case "missing_arguments": message = ControlStrings.format("control.error.missingArguments", "%1$@ requires %2$@", arg(0), arg(1))
        case "argument_expects":
            message = ControlStrings.format("control.error.argumentExpects", "%1$@ argument '%2$@' expects %3$@", arg(0), arg(1), arg(2))
        case "target_shape": message = ControlStrings.text("control.error.targetShape", "target must be kind:id")
        case "target_id_empty": message = ControlStrings.text("control.error.targetIDEmpty", "target id is empty")
        case "no_target": message = ControlStrings.format("control.error.noTarget", "%@ does not take a target", arg(0))
        case "wrong_target_kind":
            message = ControlStrings.format("control.error.wrongTargetKind", "%1$@ takes a target of kind %2$@, not %3$@", arg(0), arg(1), arg(2))
        case "expected_json_object": message = ControlStrings.text("control.error.expectedJSONObject", "Expected JSON object")
        case "must_be_string": message = ControlStrings.format("control.error.mustBeString", "%@ must be a string", arg(0))
        case "must_be_boolean": message = ControlStrings.format("control.error.mustBeBoolean", "%@ must be true or false", arg(0))
        case "caller_unnamed": message = "caller must name agent_session, terminal_id, or home_chat"
        case "batch_ops_shape": message = ControlStrings.text("control.error.batchOpsShape", "params.ops must be a non-empty array of action.run params")
        case "batch_member_per_op":
            message = ControlStrings.format("control.error.batchMemberPerOp", "%@ applies to the whole action.batch, not to one op", arg(0))
        case let id: message = "invalid params (\(id))"
        }
        let failure = ControlError.invalidParams(message, data: error["data"])
        return error["op"]?.intValue.map { failure.atBatchOp($0) } ?? failure
    }

    /// `{kind, id}`.
    static func target(_ value: JSONValue?) -> ControlTargetRef? {
        guard let kind = value?["kind"]?.stringValue, let id = value?["id"]?.stringValue else { return nil }
        return ControlTargetRef(kind: kind, id: id)
    }

    /// `{string}`, `{int}`, `{bool}` or `{target: {kind, id}}`.
    static func value(_ value: JSONValue) -> ControlValue? {
        if let text = value["string"]?.stringValue { return .string(text) }
        if let number = value["int"]?.doubleValue.flatMap({ Int(exactly: $0) }) { return .int(number) }
        if let flag = value["bool"]?.boolValue { return .bool(flag) }
        return target(value["target"]).map(ControlValue.target)
    }
}
