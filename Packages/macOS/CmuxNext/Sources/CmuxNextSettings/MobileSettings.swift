/// `mobile.*` in cmux.json: phones reaching this Mac. `allowIPhoneConnections`
/// (on by default since 2026-11-20, cmux#13742) lets the app run its cmux iPhone host while an
/// account is signed in, so the cmux app on the same account's iPhone
/// can open this Mac's workspaces, terminals and agent chats once the person allowed that phone.
/// `siteDataHandoff` (off by default) shares the current Mac browser tab's cookies and site storage
/// when the person opens that tab on an iPhone. Only the person changes these switches (agent policy
/// `userOnly`).
/// `autoApprovePhones` (off by default) skips that Allow for the account's own phones.
/// `fastRelayFailover` and `warmRelay` (off until tested on a real phone) start the iPhone host with
/// fast relay failover (cmux#70649) and a warm relay beside a direct connection (RFD 0229).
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
    /// A new phone of the signed-in account pairs without the "Allow … to connect?" prompt.
    public var autoApprovePhones = MobileSettings.autoApprovePhonesDefault
    /// Leave a relay that stops answering in about a second, not at the next keepalive.
    public var fastRelayFailover = MobileSettings.fastRelayFailoverDefault
    /// Keep a relay joined beside a direct connection.
    public var warmRelay = MobileSettings.warmRelayDefault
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
        if let value = reader.bool("autoApprovePhones") { settings.autoApprovePhones = value }
        if let value = reader.bool("fastRelayFailover") { settings.fastRelayFailover = value }
        if let value = reader.bool("warmRelay") { settings.warmRelay = value }
        if let value = reader.choice("terminalSizing", MobileTerminalSizing.self) { settings.terminalSizing = value }
        diagnostics = reader.diagnostics
        if case .array(let items) = root.value(at: terminalSizingOrderPath) {
            var seen = Set<String>()
            settings.terminalSizingOrder = items.compactMap(\.stringValue).filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        return settings
    }
}
