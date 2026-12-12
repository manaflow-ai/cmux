import Foundation

/// `device-setup {device, verb}`: Set Up cmux (`setup`) or Start cmux (`start`) on one of the person's own Macs,
/// run by the daemon (the same steps as `cmux device setup|start`). The request is generated from the schema
/// (cmux-tui/bindings/codegen/swift_app/bindings.json); the reply is the run's summary `{device, summary, changed}`.
/// A daemon without it answers unknown command: the app hides the buttons then.
extension DeviceSetupRequest {
    /// The event each step arrives as, before the reply, with the fields of the CLI's step line.
    public static let stepEvent = "device-setup-step"

    public static func isUnknownCommand(_ error: any Error) -> Bool {
        guard case let DaemonError.command(_, message, _, _, _) = error else { return false }
        let text = message.lowercased()
        return text.contains("unknown variant") || text.contains("unknown command") || text.contains("unknown cmd")
    }
}
