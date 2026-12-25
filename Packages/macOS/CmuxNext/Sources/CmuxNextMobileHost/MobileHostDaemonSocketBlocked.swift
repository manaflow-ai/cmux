import Foundation

/// What `IPhoneHostService.Dependencies.daemonSocket` throws when policy turned cmux-tui's endpoint off: the
/// one socket failure the start does not wait out.
public nonisolated struct MobileHostDaemonSocketBlocked: Error, Sendable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}
