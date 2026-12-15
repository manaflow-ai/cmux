public import Foundation

// `cloud-host-replica-v1` (plans/cmux-next/object-sync/DESIGN.md phase 3, cmux-tui/spec/commands.md). The
// requests are generated from the schema (cmux-tui/bindings/codegen/swift_app/bindings.json).

extension CloudHostReplicaSetRequest: CustomStringConvertible {
    /// Never the install token.
    public var description: String { "cloud-host-replica-set(\(apiBaseURL), expires_at: \(expiresAt))" }
}
