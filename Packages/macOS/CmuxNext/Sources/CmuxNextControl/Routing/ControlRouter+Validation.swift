public import CmuxNextSettings
import Foundation

/// Schema validation for `action.run`, done on the connection's task so only
/// the validated request reaches the main actor.
extension ControlRouter {
    static func resolveAction(_ params: [String: JSONValue], in catalog: ControlCatalog) throws -> ControlActionInfo {
        guard let name = (params["action"] ?? params["id"] ?? params["cli_name"])?.stringValue, !name.isEmpty else {
            throw ControlError.invalidParams(ControlStrings.text("control.error.actionParamRequired", "params.action is required (an action id or CLI name)"))
        }
        // A CLI verb (`cli: true`) names only actions marked for the CLI,
        // by CLI name, so a GUI-only action is never reachable that way.
        if params["cli"]?.boolValue == true {
            guard let action = catalog.resolveCLIName(name), action.isCLI else {
                throw ControlError(code: "not_found", message: ControlStrings.format("control.error.unknownCLIAction", "No CLI command '%@'", name),
                                   data: ["action": .string(name), "cli": true])
            }
            try refuseDisabledFeature(action, name)
            return action
        }
        guard let action = catalog.resolve(name) else {
            throw ControlError(code: "not_found", message: ControlStrings.format("control.error.unknownAction", "Unknown action '%@'", name), data: ["action": .string(name)])
        }
        try refuseDisabledFeature(action, name)
        return action
    }

    /// `feature.disabled` for an action whose feature an administrator turned off.
    static func refuseDisabledFeature(_ action: ControlActionInfo, _ name: String) throws {
        guard let feature = action.disabledFeature else { return }
        try check(.featureDisabled(feature), action: name)
    }

    /// Checks target and arguments against the schema (Rust `control_rules_validate`, ``ControlRules``).
    /// `connection` decides whether the caller may name the user
    /// (``ControlOrigin``): a socket caller never may.
    static func validatedRequest(for action: ControlActionInfo, params: [String: JSONValue], knownKinds: [String],
                                 connection: ControlConnectionID) throws -> ControlActionRequest {
        var request = ControlActionRequest(actionID: action.id)
        if let origin = try ControlOrigin().validated(params["origin"], connection: connection) {
            request.origin = origin
        }
        let reply = try ControlRules.call("control_rules_validate", [
            "action": .object(["id": .string(action.id), "targets": .array(action.targets.map(JSONValue.string)),
                               "arguments": .array(action.arguments.map(\.rulesJSON))]),
            "params": .object(params), "known_kinds": .array(knownKinds.map(JSONValue.string)),
        ])
        let given = reply["request"]
        if let focus = given?["focus"]?.boolValue { request.focus = focus }
        if let background = given?["background"]?.boolValue { request.background = background }
        request.besideTargetChat = given?["beside_chat"]?.boolValue ?? false
        request.target = ControlRules.target(given?["target"])
        for (name, value) in given?["arguments"]?.objectValue ?? [:] {
            if let value = ControlRules.value(value) { request.arguments.updateValue(value, forKey: name) }
        }
        return request
    }

    /// Parses `kind:id`, `{kind, id}`, or a bare id (the kind its public-id prefix names, else the first allowed
    /// kind), as `validatedRequest` reads `target`.
    static func target(from raw: JSONValue, allowedKinds: [String], knownKinds: [String], action: String) throws -> ControlTargetRef {
        let reply = try ControlRules.call("control_rules_validate", [
            "action": .object(["id": .string(action), "targets": .array(allowedKinds.map(JSONValue.string))]),
            "params": .object(["target": raw]), "known_kinds": .array(knownKinds.map(JSONValue.string)),
        ])
        guard let target = ControlRules.target(reply["request"]?["target"]) else { throw ControlRules.refusal(["id": "target_shape"]) }
        return target
    }

    /// An argument name with case, `-` and `_` folded away: `prompt-id`, `prompt_id` and `promptId` are one name.
    static func foldedArgumentName(_ name: String) -> String { normalizedKind(name) }

    /// Case, `-` and `_` dropped, so `workspaceGroup`, `workspace_group`, and `workspace-group` name the same kind.
    static func normalizedKind(_ kind: String) -> String {
        kind.lowercased().filter { $0 != "-" && $0 != "_" }
    }
}

extension ControlArgumentInfo {
    /// The argument as `control_rules_validate` reads it: ``json`` and whether a target supplies it.
    var rulesJSON: JSONValue {
        guard case .object(var members) = json else { return json }
        members["supplied_by_target"] = .bool(isSuppliedByTarget)
        return .object(members)
    }
}
