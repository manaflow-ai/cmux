import CmuxNextSettings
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

    /// Checks target and arguments against the schema.
    /// `connection` decides whether the caller may name the user
    /// (``ControlOrigin``): a socket caller never may.
    static func validatedRequest(for action: ControlActionInfo, params: [String: JSONValue], knownKinds: [String],
                                 connection: ControlConnectionID) throws -> ControlActionRequest {
        var request = ControlActionRequest(actionID: action.id)
        if let origin = try ControlOrigin().validated(params["origin"], connection: connection) {
            request.origin = origin
        }
        if let focus = params["focus"], !focus.isNull {
            guard let value = focus.boolValue else {
                throw ControlError.invalidParams(ControlStrings.text("control.error.focusShape", "focus must be true or false"))
            }
            request.focus = value
        }
        if let background = params["background"], !background.isNull {
            guard let value = background.boolValue else {
                throw ControlError.invalidParams(ControlStrings.text("control.error.backgroundShape", "background must be true or false"))
            }
            request.background = value
        }
        request.besideTargetChat = params["beside_chat"]?.boolValue ?? false
        if let rawTarget = params["target"], !rawTarget.isNull {
            request.target = try target(from: rawTarget, allowedKinds: action.targets, knownKinds: knownKinds, action: action.id)
        }
        let rawArguments: [String: JSONValue]
        switch params["args"] ?? params["arguments"] {
        case .object(let members): rawArguments = members
        case nil, .null: rawArguments = [:]
        default: throw ControlError.invalidParams(ControlStrings.text("control.error.argsShape", "args must be an object of name: value"))
        }
        if !rawArguments.isEmpty {
            var schema: [String: ControlArgumentInfo] = [:]
            schema.reserveCapacity(action.arguments.count)
            for argument in action.arguments where schema[argument.name] == nil {
                schema[argument.name] = argument
            }
            var foldedCache: [String: String]?
            func foldedLookup(_ given: String) -> String? {
                if foldedCache == nil {
                    var map: [String: String] = [:]
                    map.reserveCapacity(action.arguments.count)
                    for argument in action.arguments {
                        let key = Self.foldedArgumentName(argument.name)
                        if map[key] == nil { map[key] = argument.name }
                    }
                    foldedCache = map
                }
                return foldedCache?[Self.foldedArgumentName(given)]
            }
            // The spelling that named each argument: two spellings of one argument (`promptId` and `prompt-id`) are refused,
            // never one silently overwriting the other.
            var givenAs: [String: String] = [:]
            givenAs.reserveCapacity(rawArguments.count)
            request.arguments.reserveCapacity(rawArguments.count)
            let orderedPairs: [(key: String, value: JSONValue)]
            if rawArguments.count <= 1 {
                orderedPairs = Array(rawArguments)
            } else {
                orderedPairs = rawArguments.sorted(by: { $0.key < $1.key })
            }
            for (given, raw) in orderedPairs {
                // Rooms became Spaces: `--room` still names the `space` argument. A spelling the schema does not use
                // (`prompt-id`, `prompt_id` or `promptId` for one named another way) names the argument it folds to:
                // the CLI sends `--prompt-id` as `promptId`, and one drifted name failed `cmux cloud start-chat`.
                let name: String
                if schema[given] != nil {
                    name = given
                } else if let renamed = Self.renamedArguments[given], schema[renamed] != nil {
                    name = renamed
                } else if let foldedName = foldedLookup(given) {
                    name = foldedName
                } else {
                    name = given
                }
                guard let argument = schema[name] else {
                    throw ControlError.invalidParams(
                        ControlStrings.format("control.error.noSuchArgument", "%1$@ has no argument '%2$@'", action.id, name),
                        data: ["valid": .array(action.arguments.map { .string($0.name) })]
                    )
                }
                if let earlier = givenAs[name] {
                    throw ControlError.invalidParams(
                        ControlStrings.format("control.error.argumentGivenTwice", "%1$@ argument '%2$@' is given twice, as '%3$@' and '%4$@'",
                                              action.id, name, earlier, given),
                        data: ["argument": .string(name), "given": .array([.string(earlier), .string(given)])]
                    )
                }
                givenAs[name] = given
                request.arguments.updateValue(try value(raw, for: argument, action: action.id, knownKinds: knownKinds), forKey: name)
            }
        }
        let interactive = params["interactive"]?.boolValue ?? false
        if !interactive {
            var missing: [String] = []
            for argument in action.arguments where argument.isRequired && request.arguments.index(forKey: argument.name) == nil && !argument.isSupplied(by: request.target) {
                missing.append(argument.name)
            }
            if !missing.isEmpty {
                throw ControlError.invalidParams(
                    ControlStrings.format("control.error.missingArguments", "%1$@ requires %2$@", action.id, missing.map { "--\($0)" }.joined(separator: ", ")),
                    data: ["missing": .array(missing.map(JSONValue.string))]
                )
            }
        }
        return request
    }

    /// Old argument names and the ones that replaced them (data-model.md 3.4).
    static let renamedArguments = ["room": "space", "machine": "host"]

    /// An argument name with case, `-` and `_` folded away: `prompt-id`, `prompt_id` and `promptId` are one name.
    static func foldedArgumentName(_ name: String) -> String {
        foldIdentifier(name)
    }

    static func value(_ raw: JSONValue, for argument: ControlArgumentInfo, action: String, knownKinds: [String]) throws -> ControlValue {
        func fail(_ expected: String) -> ControlError {
            .invalidParams(ControlStrings.format("control.error.argumentExpects", "%1$@ argument '%2$@' expects %3$@", action, argument.name, expected), data: ["argument": .string(argument.name)])
        }
        switch argument.kind {
        case .string:
            switch raw {
            case .string(let text): return .string(text)
            case .number, .bool: return .string(raw.compactText)
            default: throw fail("a string")
            }
        case .int:
            let number = raw.intValue ?? raw.stringValue.flatMap { Int($0.trimmingCharacters(in: .whitespaces), radix: 10) }
            guard let number else { throw fail("an integer") }
            if let range = argument.range, !range.contains(number) { throw fail("an integer in \(range.lowerBound)...\(range.upperBound)") }
            return .int(number)
        case .bool:
            if let flag = raw.boolValue { return .bool(flag) }
            switch raw.stringValue?.lowercased() ?? raw.intValue.map(String.init) {
            case "true", "yes", "on", "1": return .bool(true)
            case "false", "no", "off", "0": return .bool(false)
            default: throw fail("true or false")
            }
        case .enumeration:
            guard let rawString = raw.stringValue else {
                throw fail("one of \(argument.choices.map(\.value).joined(separator: ", "))")
            }
            let text = Self.trimASCIIOrUnicodeSpaces(rawString)
            guard let choice = argument.choices.first(where: { Self.equalsCaseInsensitive($0.value, text) }) else {
                throw fail("one of \(argument.choices.map(\.value).joined(separator: ", "))")
            }
            return .string(choice.value)
        case .target:
            let kind = argument.targetKind.map { [$0] } ?? []
            return .target(try target(from: raw, allowedKinds: kind, knownKinds: knownKinds, action: action))
        }
    }

    /// Parses `kind:id`, `{kind, id}`, or a bare id (the first allowed kind).
    /// Kinds match after dropping case, `-`, and `_`, so `workspaceGroup`,
    /// `workspace_group`, and `workspace-group` name the same kind.
    static func target(from raw: JSONValue, allowedKinds: [String], knownKinds: [String], action: String) throws -> ControlTargetRef {
        let kindText: String?
        let id: String
        switch raw {
        case .string(let text):
            let trimmed = trimASCIIOrUnicodeSpaces(text)
            if let colon = trimmed.firstIndex(of: ":") {
                let prefixSub = trimmed[..<colon]
                let prefix = String(prefixSub)
                if knownKinds.contains(where: { matchesNormalized($0, prefix) })
                    || allowedKinds.contains(where: { matchesNormalized($0, prefix) }) {
                    kindText = prefix
                    id = String(trimmed[trimmed.index(after: colon)...])
                } else {
                    kindText = nil
                    id = trimmed
                }
            } else {
                kindText = nil
                id = trimmed
            }
        case .object(let members):
            kindText = members["kind"]?.stringValue
            id = members["id"]?.stringValue ?? ""
        default:
            throw ControlError.invalidParams(ControlStrings.text("control.error.targetShape", "target must be kind:id"))
        }
        guard !id.isEmpty else { throw ControlError.invalidParams(ControlStrings.text("control.error.targetIDEmpty", "target id is empty")) }
        guard !allowedKinds.isEmpty else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.noTarget", "%@ does not take a target", action))
        }
        guard let kindText else {
            // A bare public id names its kind by its prefix (`tab_…`, `pane_…`, `ws_…`): an action that
            // takes more than one kind (a pane or a tab) resolves it as that kind, not as its first.
            let named = allowedKinds.first { kind in
                matchesPublicIDPrefix(id, kind: kind)
            }
            return ControlTargetRef(kind: named ?? allowedKinds[0], id: id)
        }
        guard let kind = allowedKinds.first(where: { matchesNormalized($0, kindText) }) else {
            throw ControlError.invalidParams(
                ControlStrings.format("control.error.wrongTargetKind", "%1$@ takes a target of kind %2$@, not %3$@", action, allowedKinds.joined(separator: "|"), kindText),
                data: ["targets": .array(allowedKinds.map(JSONValue.string))]
            )
        }
        return ControlTargetRef(kind: kind, id: id)
    }

    static func normalizedKind(_ kind: String) -> String {
        foldIdentifier(kind)
    }

    static func foldIdentifier(_ text: String) -> String {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return "" }
        var needsTransform = false
        for byte in utf8 {
            if byte >= 0x80 {
                return String(text.lowercased().filter { $0 != "-" && $0 != "_" })
            }
            if byte == 0x2D || byte == 0x5F || (byte >= 0x41 && byte <= 0x5A) {
                needsTransform = true
            }
        }
        guard needsTransform else { return text }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        for byte in utf8 {
            if byte == 0x2D || byte == 0x5F { continue }
            out.append((byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte)
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func matchesNormalized(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.utf8
        let b = rhs.utf8
        var i = a.startIndex
        var j = b.startIndex
        let aEnd = a.endIndex
        let bEnd = b.endIndex
        while i < aEnd || j < bEnd {
            while i < aEnd && (a[i] == 0x2D || a[i] == 0x5F) { a.formIndex(after: &i) }
            while j < bEnd && (b[j] == 0x2D || b[j] == 0x5F) { b.formIndex(after: &j) }
            if i == aEnd || j == bEnd {
                return i == aEnd && j == bEnd
            }
            let ba = a[i]
            let bb = b[j]
            if ba >= 0x80 || bb >= 0x80 {
                return foldIdentifier(lhs) == foldIdentifier(rhs)
            }
            let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
            let lb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
            if la != lb { return false }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func matchesPublicIDPrefix(_ id: String, kind: String) -> Bool {
        if matchesNormalized(kind, "workspace") {
            return id.hasPrefix("ws_")
        }
        let idUTF8 = id.utf8
        let kindUTF8 = kind.utf8
        var i = idUTF8.startIndex
        var j = kindUTF8.startIndex
        let iEnd = idUTF8.endIndex
        let jEnd = kindUTF8.endIndex
        while j < jEnd {
            let kb = kindUTF8[j]
            if kb == 0x2D || kb == 0x5F {
                kindUTF8.formIndex(after: &j)
                continue
            }
            if kb >= 0x80 {
                return id.hasPrefix("\(foldIdentifier(kind))_")
            }
            guard i < iEnd else { return false }
            let ib = idUTF8[i]
            if ib >= 0x80 {
                return id.hasPrefix("\(foldIdentifier(kind))_")
            }
            let lk = (kb >= 0x41 && kb <= 0x5A) ? (kb | 0x20) : kb
            if ib != lk { return false }
            idUTF8.formIndex(after: &i)
            kindUTF8.formIndex(after: &j)
        }
        return i < iEnd && idUTF8[i] == 0x5F
    }

    private static func equalsCaseInsensitive(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.utf8
        let b = rhs.utf8
        if a.count == b.count {
            var i = a.startIndex
            var j = b.startIndex
            let aEnd = a.endIndex
            while i < aEnd {
                let ba = a[i]
                let bb = b[j]
                if ba >= 0x80 || bb >= 0x80 {
                    return lhs.lowercased() == rhs.lowercased()
                }
                let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
                let lb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
                if la != lb { return false }
                a.formIndex(after: &i)
                b.formIndex(after: &j)
            }
            return true
        }
        for byte in a where byte >= 0x80 { return lhs.lowercased() == rhs.lowercased() }
        for byte in b where byte >= 0x80 { return lhs.lowercased() == rhs.lowercased() }
        return false
    }

    private static func trimASCIIOrUnicodeSpaces(_ text: String) -> String {
        let utf8 = text.utf8
        guard let first = utf8.first, let last = utf8.last else { return text }
        if first > 0x20 && first < 0x80 && last > 0x20 && last < 0x80 {
            return text
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
