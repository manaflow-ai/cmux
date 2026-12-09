import Foundation

/// Text for links opened on the computer that printed them, and for terminal port marks.
/// Keys live in Resources/RemoteLocalhost.xcstrings.
enum LinkMachineStrings {
    static func notConnected(_ machine: String) -> String {
        String(localized: "linkMachine.notConnected", defaultValue: "\(machine) is not connected, so its localhost cannot open.",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// The help of the "this Mac" chip on a tab that a terminal of this Mac opened in a workspace with other computers.
    static var helpThisMacBound: String {
        String(localized: "linkMachine.help.thisMacBound", defaultValue: "localhost is this Mac: the terminal that opened this tab runs here.",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// The first row of the omnibar computer menu.
    static var menuHeader: String {
        String(localized: "linkMachine.menu.header", defaultValue: "Use localhost of", table: "RemoteLocalhost", bundle: .localizedModule)
    }

    static var menuThisMac: String {
        String(localized: "linkMachine.menu.thisMac", defaultValue: "This Mac", table: "RemoteLocalhost", bundle: .localizedModule)
    }

    static func portHelp(_ url: String) -> String {
        String(localized: "linkMachine.port.help", defaultValue: "Open \(url) in the browser", table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// The chip of a browser tab bound to this Mac (``RemoteLocalhostService/badge(for:url:engine:known:)``): only a
    /// tab a link or a menu put on this Mac shows it, so two tabs of one workspace each name their own localhost.
    static func localChip(bound: String?, local: String) -> (text: String, help: String)? {
        bound == local ? (RemoteLocalhostStrings.thisMac, helpThisMacBound) : nil
    }
}
