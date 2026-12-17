import CmuxNextSettings
import Foundation

extension ControlProgramApprovals {
    /// `socket.approvals.list` (every program the person allowed, and what for) and `socket.approvals.revoke {key,
    /// use?}` (take back one use, or all of a program's): `cmux app access list|revoke`. Neither can add a program: only the
    /// person's click on cmux's card does.
    public func controlMethods() -> [ControlMethod] {
        [
            .async("socket.approvals.list") { [self] _ in
                ["programs": .array(all.map { program in
                    .object(["key": .string(program.identity.key), "name": .string(program.name), "path": .string(program.path),
                             "signer": .string(program.identity.signer),
                             "uses": .array(program.uses.map(\.rawValue).sorted().map(JSONValue.string)),
                             "approved_at": .string(program.approvedAt.formatted(.iso8601))])
                }), "uses": .array(ControlSensitiveUse.allCases.map { .string($0.rawValue) })]
            },
            .async("socket.approvals.revoke") { [self] call in
                guard let key = call.params["key"]?.stringValue, !key.isEmpty else {
                    throw ControlError.invalidParams("params.key is required: a program's key from socket.approvals.list")
                }
                var use: ControlSensitiveUse?
                if let raw = call.params["use"]?.stringValue {
                    guard let named = ControlSensitiveUse(rawValue: raw) else {
                        throw ControlError.invalidParams("params.use must be one of " + ControlSensitiveUse.allCases.map(\.rawValue).joined(separator: ", "))
                    }
                    use = named
                }
                return ["revoked": .bool(revoke(key: key, use: use)), "key": .string(key)]
            },
        ]
    }
}
