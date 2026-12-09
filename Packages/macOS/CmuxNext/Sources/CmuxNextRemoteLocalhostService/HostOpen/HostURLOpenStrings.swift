import Foundation

/// Text of host-requested opens (``HostURLOpens``). Keys live in Resources/RemoteLocalhost.xcstrings.
public enum HostURLOpenStrings {
    /// A page that waits for the person's click: the site, the sender's tab and its computer.
    static func held(site: String, tab: String, machine: String) -> String {
        String(format: String(localized: "remoteLocalhost.hostOpen.held",
                              defaultValue: "A program in “%1$@” on %2$@ asks to open %3$@.",
                              table: "RemoteLocalhost", bundle: .localizedModule), tab, machine, site)
    }

    /// The button that opens a held page.
    public static var open: String {
        String(localized: "remoteLocalhost.hostOpen.open", defaultValue: "Open", table: "RemoteLocalhost", bundle: .localizedModule)
    }
}
