import Foundation

/// A space's default computer when it is not a session (`defaults.computer`, plans/cmux-next/remote-spaces-DESIGN.md
/// D5): cmux Cloud with an environment, where each new workspace gets its own new machine booted from that
/// environment. The space names no machine. This Mac and an SSH host stay `default_session_id`.
///
/// Wire shape (the daemon validates it, cmux-tui-core `personal_store/space_computer.rs`):
/// `{"kind": "cloud", "environment": "<id>", "label": "<name when picked>"}`.
public struct SpaceComputerRecord: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case cloud
    }

    public var kind: Kind
    /// The Cloud environment's id (repository and image) each new machine boots from.
    public var environment: String
    /// The environment's name when the person picked it, for the Computer row with no Cloud read.
    public var label: String?

    public init(cloudEnvironment environment: String, label: String?) {
        kind = .cloud
        self.environment = environment
        self.label = label
    }
}
