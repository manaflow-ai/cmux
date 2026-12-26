import Foundation

/// Text of Settings > Devices' pairing tickets (Resources/AddDevice.xcstrings).
public nonisolated struct PairingTicketsStrings {
    public nonisolated init() {}
    private static func s(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AddDevice", bundle: .localizedModule)
    }
    private static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// The CLI's refusal names this title and ``make`` (`cmux host ticket new`, acpmux `cli/pairing.rs`).
    static var title: String { s("devices.pairing.title", "Pairing Tickets") }
    static func help(minutes: Int) -> String {
        String(format: s("devices.pairing.help", "A ticket lets one other computer use the agent chats on this Mac. It works once, for %1$@ minutes. The computer that uses it keeps its access until you revoke it."), String(minutes))
    }
    static var make: String { s("devices.pairing.make", "Make Ticket and Copy Command") }
    static func made(until: Date, port: Int?) -> String {
        let copied = String(format: s("devices.pairing.made", "The command is copied. Run it on the other computer before %1$@. It works once."), time(until))
        guard let port else { return copied }
        return copied + " " + String(format: s("devices.pairing.forward", "First, on the other computer, forward port %1$@ to this Mac: ssh -N -L %1$@:127.0.0.1:%1$@ USER@THIS-MAC"), String(port))
    }
    static var makeFailed: String { s("devices.pairing.makeFailed", "cmux could not make a ticket. Its background service may not be running.") }
    static var list: String { s("devices.pairing.list", "Tickets and Paired Computers") }
    static var empty: String { s("devices.pairing.empty", "No open tickets and no paired computers.") }
    static var unread: String { s("devices.pairing.unread", "cmux could not read the tickets and paired computers.") }
    static var ticket: String { s("devices.pairing.ticket", "Ticket") }
    static func open(until: Date) -> String { String(format: s("devices.pairing.open", "Not used, works until %1$@"), time(until)) }
    /// acpmux's role, in the words the device list uses for it.
    static func role(_ role: String) -> String {
        switch role {
        case "client": AddDeviceStrings.role("uses-this")
        case "read-only": AddDeviceStrings.role("watch-only")
        case "daemon": AddDeviceStrings.role("runs-agents")
        default: role
        }
    }
    static var revoke: String { s("devices.pairing.revoke", "Revoke") }
    static var revokeConfirm: String { s("devices.pairing.revokeConfirm", "Revoke Now") }
    static var revokeHelp: String { s("devices.pairing.revokeHelp", "It stops working at once, and its open connections close.") }
    static var revokeFailed: String { s("devices.pairing.revokeFailed", "cmux could not revoke it. It may still work.") }
}
