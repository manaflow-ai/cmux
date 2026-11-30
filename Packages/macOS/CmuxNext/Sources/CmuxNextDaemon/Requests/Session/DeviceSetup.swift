import Foundation

/// `DeviceSetupRequest` is generated (swift_app/bindings.json, Session family).
extension DeviceSetupRequest {
    /// The event each step arrives as, before the reply.
    public static let stepEvent = "device-setup-step"

    /// Whether `error` is a daemon's refusal of a command it does not know (an older cmux-tui).
    public static func isUnknownCommand(_ error: any Error) -> Bool {
        guard case let DaemonError.command(_, message, _, _, _) = error else { return false }
        let text = message.lowercased()
        return text.contains("unknown variant") || text.contains("unknown command") || text.contains("unknown cmd")
    }
}
