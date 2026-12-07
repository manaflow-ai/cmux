public import CmuxNextDevices

/// The machine a Full Control screen shows, for Open Terminal and Run Command: its hub record's id and
/// physical machine id (``HubDevice/machineId``), the name the tab shows, and its platform.
public struct MacScreenTerminalTarget: Equatable, Sendable {
    public var deviceID: String
    public var name: String
    public var machineID: String?
    public var platform: DevicePlatform?

    public init(deviceID: String, name: String, machineID: String? = nil, platform: DevicePlatform? = nil) {
        self.deviceID = deviceID; self.name = name; self.machineID = machineID; self.platform = platform
    }
}

/// What a Mac Screen tab asks of the app that hosts its tabs.
public struct MacScreenTabEvents {
    /// Tab `key`'s title changed (the Mac was renamed, the tab shows another record).
    public var titleChanged: (String) -> Void = { _ in }
    /// The home page of tab `key` asks for `record` in a new tab beside it (a person's open).
    public var openInNewTab: (MacScreenRecord, String) -> Void = { _, _ in }
    /// Tab `key` asks to close.
    public var closeTab: (String) -> Void = { _ in }
    /// A person asked tab `key` to show `record` instead (Connect on the home
    /// page, Home on a screen): the host opens `record` as a new tab right
    /// after `key`, selects it, then closes `key`, so the tab's route names
    /// what it shows. False when it cannot (no pane lists `key`): the tab
    /// shows `record` itself.
    public var replaceTab: (MacScreenRecord, String) -> Bool = { _, _ in false }
    /// The store tab id of tab `key` (a tab the pane's daemon keeps and
    /// restores), nil for an app-only tab. For `debug.mac_screen`.
    public var storeTabID: (String) -> String? = { _ in nil }
    /// Titles that come from routes changed (device names were read or
    /// renamed): strips draw their unopened Mac Screen tabs again.
    public var routeTitlesChanged: () -> Void = {}
    /// A person pressed Sign In where a tab or the home page says to sign in to cmux: the host
    /// starts the cmux sign-in (the app's `palette.auth.signIn`).
    public var signIn: () -> Void = {}
    /// A person chose Open Terminal on NAME (`command` nil) or Run Command on NAME… in a Full Control
    /// screen of device `deviceID` (its hub id) named `name`: the host opens a terminal on that machine
    /// over the machine's own route, where that machine decides (Leo, 2026-11-29: "we should be able to
    /// just send commands to the remote machine by default").
    public var openTerminal: (_ target: MacScreenTerminalTarget, _ command: String?) -> Void = { _, _ in }
    /// A person clicked Allow Screen Sharing for the daemon that reported a missing macOS grant.
    public var openGrant: ((_ daemonId: String, _ deviceId: String, _ grant: HubScreenShare.Grant) -> Void)?

    public init() {}
}
