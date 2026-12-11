import Foundation

/// Text for links opened on the computer that printed them, and for terminal port marks.
/// Keys live in Resources/RemoteLocalhost.xcstrings.
enum LinkMachineStrings {
    static func notConnected(_ machine: String) -> String {
        String(localized: "linkMachine.notConnected", defaultValue: "\(machine) is not connected, so its localhost cannot open.",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// A tab of another computer's terminal that names no computer: nothing opens beside it (never on this Mac instead).
    static var computerUnknown: String {
        String(localized: "linkMachine.computerUnknown", defaultValue: "cmux does not know which computer this terminal runs on, so no tab opens beside it.",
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

    /// A loopback link of a computer that runs an older cmux.
    static func needsUpdate(_ machine: String) -> String {
        String(localized: "linkMachine.needsUpdate", defaultValue: "Update cmux on \(machine) to open its localhost here.",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// A loopback link of a computer whose localhost the person turned off (`browser.remoteLocalhost`).
    static func turnedOff(_ machine: String) -> String {
        String(localized: "linkMachine.turnedOff", defaultValue: "The localhost of \(machine) is turned off in settings (browser.remoteLocalhost).",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// A connected computer whose localhost could not be reached (its forward did not start).
    static func unreachable(_ machine: String) -> String {
        String(localized: "linkMachine.unreachable", defaultValue: "cmux could not reach the localhost of \(machine).",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }

    /// Open Port in Browser on a tab whose terminal shows no listening port.
    static var noPort: String {
        String(localized: "linkMachine.port.none", defaultValue: "This terminal shows no port that listens.",
               table: "RemoteLocalhost", bundle: .localizedModule)
    }
}
