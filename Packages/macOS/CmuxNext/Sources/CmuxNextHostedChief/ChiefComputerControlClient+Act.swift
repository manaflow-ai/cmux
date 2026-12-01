public import CmuxNextActions
public import CmuxNextHomeEngine
import Foundation

// `cmux cloud chief-computer --chief <id> --op <op> [--args <json>]`: a Chief of this Mac drives its own computer
// (Set Up Computer in its profile; backend chief-brain/local-computer-routes.ts `POST …/computer/act`). Its
// `cloud_computer` tool runs it for the `chief:<id>` computer its engine.json names.
//
// Trust: the Worker holds every rule (the owner's session only, the lease: refused with
// computer.human_has_control while the person holds it). This app adds one: a change from another client
// (`remote`: a phone, another Mac) is refused, as for `cloud.computerControl`.
extension ChiefComputerControlClient {
    /// One `cloud.chiefComputer` run: the route's value as the result's fields, or its refusal with its code.
    @MainActor
    public func actEffect(_ invocation: ActionInvocation) -> ActionEffect {
        if (ActionRunScope.current?.origin ?? invocation.origin) == .remote {
            return .refused(String(localized: "cloud.chiefComputer.remote", defaultValue: "Only this Mac drives its Chief's computer.", table: "HostedChief", bundle: .localizedModule))
        }
        // The key and the body, for a Chief of this Mac and one of the route's ops (backend ACT_OPS): Rust
        // `chief_settings.computerActPlan`; nil refuses, also without the rules.
        nonisolated struct Request: Encodable { let chief: String; let op: String; let args: String? }
        let request = Request(chief: invocation["chief"]?.stringValue ?? "", op: invocation["op"]?.stringValue ?? "", args: invocation["args"]?.stringValue)
        guard let plan = try? ChiefHomeRules.ruleObject("chief_settings.computerActPlan", request),
              let key = plan["key"] as? String, let body = plan["body"] as? [String: Any] else {
            return .refused(String(localized: "cloud.chiefComputer.invalid", defaultValue: "Name the Chief's computer (chief:<id>) and one of its ops.", table: "HostedChief", bundle: .localizedModule))
        }
        return .applied(result: {
            do {
                let value = try await act(agent: key, body)
                return .success(value.compactMapValues(Self.resultValue))
            } catch let failure as Failure {
                return .failure(ActionWorkFailure(code: failure.code ?? "computer.unreachable", reason: failure.errorDescription ?? ""))
            } catch {
                return .failure(ActionWorkFailure(String(describing: error)))
            }
        })
    }

    /// A JSON value as a result field; nil for what JSON does not carry.
    static func resultValue(_ json: Any) -> ActionResultValue? {
        switch json {
        case let value as String: .string(value)
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID(): .bool(value.boolValue)
        case let value as NSNumber: value.doubleValue == value.doubleValue.rounded() ? .int(value.intValue) : .double(value.doubleValue)
        case let value as [Any]: .array(value.compactMap(resultValue))
        case let value as [String: Any]: .object(value.compactMapValues(resultValue))
        case is NSNull: .null
        default: nil
        }
    }
}
