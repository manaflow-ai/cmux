import CmuxNextCompat
import Foundation

/// The words of network access the person reads: errors, the confirmation sheet and the
/// endpoints the Settings page lists (`EngineNetwork.xcstrings`).
nonisolated enum EngineNetworkStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "EngineNetwork", bundle: .module.inAppLanguage)
    }

    static var noPrivateAddress: String {
        text("engineNetwork.error.noPrivateAddress",
             "This Mac has no local network or Tailscale address. Join a network, then turn network access on again.")
    }
    static func portInUse(_ port: UInt16) -> String {
        String(format: text("engineNetwork.error.portInUse",
                            "Another app is using port %@. Turn network access on again to pick another port."), String(port))
    }
    static var busy: String { text("engineNetwork.error.busy", "Network access is still changing. Try again in a moment.") }
    static var refusedByPolicy: String {
        text("engineNetwork.error.refusedByPolicy", "This Mac's policy does not allow network access. It stays off.")
    }
    static var superseded: String { text("engineNetwork.error.superseded", "Network access was turned off.") }
    static var notConfirmed: String { text("engineNetwork.error.notConfirmed", "Network access stays off.") }
    static var noReport: String {
        text("engineNetwork.error.noReport", "The agent engine did not report where it listens. Network access stays off.")
    }
    static var unsupported: String { text("engineNetwork.error.unsupported", "This is not available in this build.") }
    static func system(_ why: String) -> String {
        String(format: text("engineNetwork.error.system", "Network access failed: %@"), why)
    }
    static var tooManyRequests: String { text("engineNetwork.error.tooManyRequests", "Too many requests.") }

    static var confirmTitle: String { text("engineNetwork.confirm.title", "Turn on network access?") }
    static var confirmBody: String {
        text("engineNetwork.confirm.body", """
            Devices on your tailnet and your local network can reach this Mac's agents after they pair with a one-time \
            link or QR code that this Mac shows.

            Tailscale is recommended: its traffic is encrypted. Traffic on your local network is not encrypted, so \
            anyone on the same network, such as a shared Wi-Fi, can read it.
            """)
    }
    static var confirmTurnOn: String { text("engineNetwork.confirm.turnOn", "Turn On") }
    static var confirmCancel: String { text("engineNetwork.confirm.cancel", "Cancel") }

    static var lanLabel: String { text("engineNetwork.endpoint.lan", "Local network") }
    static var lanDescription: String {
        text("engineNetwork.endpoint.lan.description", "Reachable from devices on the same network. Not encrypted.")
    }
    static var tailnetLabel: String { text("engineNetwork.endpoint.tailnet", "Tailscale IP") }
    static var tailnetDescription: String {
        text("engineNetwork.endpoint.tailnet.description", "Reachable from devices on the same tailnet. Encrypted.")
    }
    static func notListening(_ code: String) -> String {
        String(format: text("engineNetwork.endpoint.notListening", "Not listening here: %@."), code)
    }
}
