import Foundation

// RFD 0125 D7.5: the Stop control a browser pane shows while an agent drives it.
extension Strings {
    static var agentDriveStop: String {
        String(localized: "browser.agentDrive.stop", defaultValue: "Stop Agent", bundle: .localizedModule)
    }
    /// The Stop control's tooltip and accessibility help (`%@` is the agent's name).
    static func agentDriveStopHelp(_ agent: String) -> String {
        String(format: String(localized: "browser.agentDrive.stop.help", defaultValue: "%@ is controlling this tab. Stop ends its control and revokes its leases.", bundle: .localizedModule), agent)
    }
}
