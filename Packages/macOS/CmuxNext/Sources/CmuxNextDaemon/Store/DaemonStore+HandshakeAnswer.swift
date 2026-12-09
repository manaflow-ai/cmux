import Foundation

extension DaemonStore {
    /// Whether the daemon serves `capability`, as its last handshake said. The answer stands through a disconnect
    /// (``identity`` is kept). Nil while the daemon has not answered yet: the tree is its launch snapshot and no
    /// handshake has completed. ``supports(_:)`` reads "not answered yet" as false; a reader that draws before the
    /// handshake asks this instead, so it does not take a launch for a daemon without the capability.
    public func serves(_ capability: String) -> Bool? {
        Self.serves(capability, identity: identity, provisional: isProvisional)
    }

    /// ``serves(_:)`` from a store's last handshake (`identity`) and whether its tree is still the launch snapshot
    /// (`provisional`). A store with no handshake and no snapshot has no daemon to wait for: false.
    public static func serves(_ capability: String, identity: DaemonIdentity?, provisional: Bool) -> Bool? {
        if let identity { return identity.supports(capability) }
        return provisional ? nil : false
    }
}
