import Foundation

/// Why a Mac is offline, as the Mac itself said before it let go (PROTOCOL.md "Why a Mac is offline";
/// the service lists it as `offlineReason`). Only what the Mac said: a Mac that went away without
/// saying (a crash, a lost network, the host restarting) has none, and the phone then says only that
/// it is offline (Aziz, 2026-11-25: "it says mac is asleep incorrect").
public enum MacOfflineReason: String, Hashable, Sendable, Codable, CaseIterable {
    /// cmux quit on the Mac.
    case quit
    /// The Mac said it was going to sleep.
    case sleep
    /// Settings > Mobile > Allow iPhone Connections was turned off on the Mac.
    case connectionsOff = "connections_off"
    /// The Mac signed out of cmux.
    case signedOut = "signed_out"

    /// The service's word; nil when there is none or this build does not know it.
    public init?(wire: String?) {
        guard let wire, let reason = MacOfflineReason(rawValue: wire) else { return nil }
        self = reason
    }

    /// The few words a list row puts after the Mac's name ("Asleep"), before its last-seen time.
    public var detail: String {
        switch self {
        case .quit: String(localized: "mobile.mac.offline.quit.detail", defaultValue: "cmux isn't open", bundle: .module)
        case .sleep: String(localized: "mobile.mac.offline.sleep.detail", defaultValue: "Asleep", bundle: .module)
        case .connectionsOff: String(localized: "mobile.mac.offline.connectionsOff.detail", defaultValue: "iPhone connections off", bundle: .module)
        case .signedOut: String(localized: "mobile.mac.offline.signedOut.detail", defaultValue: "Signed out", bundle: .module)
        }
    }

    /// The SF Symbol for a Mac offline for this reason: the moon only for a Mac that said it sleeps.
    public var symbol: String {
        switch self {
        case .quit: "app.dashed"
        case .sleep: "moon.zzz"
        case .connectionsOff: "iphone.slash"
        case .signedOut: "person.crop.circle.badge.xmark"
        }
    }
}

/// What one Mac listing says of a Mac (`online` and `offlineReason` of `hello`, `presence` and the Mac
/// routes), as the phone treats it. A Mac listed online that said it sleeps is asleep: its signaling
/// socket stays half open while it sleeps, so nothing dials it and every offline surface says it is
/// asleep; the next listing without the reason (it woke and reconnected) brings it back online. Any
/// other reason on an online Mac is ignored (the service lists one only once the Mac is offline).
public struct MacPresenceReading: Hashable, Sendable {
    public let isOnline: Bool
    public let offlineReason: MacOfflineReason?

    /// `offlineReason`: the service's word, as listed (an unknown word counts as none).
    public init(online: Bool, offlineReason wire: String?) {
        let reason = MacOfflineReason(wire: wire)
        if online {
            isOnline = reason != .sleep
            offlineReason = reason == .sleep ? .sleep : nil
        } else {
            isOnline = false
            offlineReason = reason
        }
    }
}
