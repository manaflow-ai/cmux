/// `mobile.*` in cmux.json: phones reaching this Mac. `allowIPhoneConnections`
/// (on by default since 2026-11-20, cmux#13742) lets the app run its cmux iPhone host while an
/// account is signed in, so the cmux app on the same account's iPhone
/// can do what the person can do in cmux on this Mac once the person allowed that phone.
/// `siteDataHandoff` (on by default since T45) shares the current Mac browser tab's cookies and site storage
/// when the person opens that tab on an iPhone. `phoneFolderAccess` (on by default) lets an iPhone the
/// person allowed on the phone list and open the folders cmux can open on this Mac; off, hostd stops every
/// phone's folder access at once and clears its list of allowed phones. Only the person changes these
/// switches (agent policy `userOnly`).
/// `autoApprovePhones` (off by default) skips that Allow for the account's own phones.
/// `startFromPhone` (on by default since T45) lets paired phones start cmux when it is not open, through a
/// login item that holds no account credential (cmux-next-ios PROTOCOL.md "Starting cmux from a phone").
/// T45 (Aziz, 2026-12-06: "everything should be allowed by default"): the two switches that stopped an approved
/// phone default to on; an explicit `false` the person or MDM set still turns each one off.
///
/// `terminalSizing` and `terminalSizingOrder` are this Mac's terminal sizing
/// policy (cmux-next-ios/PROTOCOL.md "Terminal sizing policy"): which viewer's
/// size a terminal takes while this Mac and phones show it at once. The
/// cmux-tui daemon reads and applies them; the iPhone app writes them through
/// the daemon (`set-host-size-policy`), and this page shows the mode.
public nonisolated struct MobileSettings: Sendable, Equatable {
    public var allowIPhoneConnections = MobileSettings.allowIPhoneConnectionsDefault
    /// Share the current tab's cookies and site storage when opening it on an iPhone.
    public var siteDataHandoff = MobileSettings.siteDataHandoffDefault
    /// iPhones may browse this Mac's folders (hostd's `folders` service, `folder_access` on its stdin).
    public var phoneFolderAccess = MobileSettings.phoneFolderAccessDefault
    /// When an agent's ask rings the phone: only while the person is away from this Mac (the default), or always
    /// (hostd's `presence` line, CMUX-2252).
    public var phoneAlerts = MobileSettings.phoneAlertsDefault
    /// A new phone of the signed-in account pairs without the "Allow … to connect?" prompt.
    public var autoApprovePhones = MobileSettings.autoApprovePhonesDefault
    /// Paired phones can start this app hidden when it is not open (`MobileStandbyAgent`).
    public var startFromPhone = MobileSettings.startFromPhoneDefault
    /// How a terminal shown on several devices is sized (`MobileTerminalSizing`).
    public var terminalSizing = MobileSettings.terminalSizingDefault
    /// Device tokens, highest first: `mac` (this Mac's own views) or `device:<id>`.
    public var terminalSizingOrder = MobileSettings.terminalSizingOrderDefault

    public init() {}

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["mobile"], diagnostics: &diagnostics) else { return settings }
        if let value = reader.bool("allowIPhoneConnections") { settings.allowIPhoneConnections = value }
        if let value = reader.bool("siteDataHandoff") { settings.siteDataHandoff = value }
        if let value = reader.bool("phoneFolderAccess") { settings.phoneFolderAccess = value }
        if let value = reader.bool("autoApprovePhones") { settings.autoApprovePhones = value }
        if let value = reader.bool("startFromPhone") { settings.startFromPhone = value }
        if let value = reader.choice("phoneAlerts", MobilePhoneAlerts.self) { settings.phoneAlerts = value }
        if let value = reader.choice("terminalSizing", MobileTerminalSizing.self) { settings.terminalSizing = value }
        diagnostics = reader.diagnostics
        if case .array(let items) = root.value(at: terminalSizingOrderPath) {
            var seen = Set<String>()
            settings.terminalSizingOrder = items.compactMap(\.stringValue).filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        return settings
    }
}
