import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextDevices
import CmuxNextWakeups
import Foundation

/// What the home page shows, as values: the page builds its rows from this
/// and again only when it changes (the snapshot boundary: rows never hold
/// the hub or the host).
struct MacScreenHomeSnapshot: Equatable {
    /// One of the user's devices that shares Mac Screen.
    struct Device: Equatable {
        var id: String
        var name: String
        var isPhone: Bool
        var online: Bool
        var macScreenShared: Bool
        /// This Mac's access to it.
        var access: MacScreenAccess
        /// The SF Symbol of the kind of device it is (a MacBook, a Mac mini), from its hub record;
        /// nil when it never said, and the row draws the iPhone or desktop icon it drew before.
        var symbol: String?

        /// The hub's online word is current (this Mac's own hub link is up); false: `online` may be stale.
        var onlineKnown = true
        /// Set up cmux, Start cmux and the run's steps (a Mac only, when the daemon knows `device-setup`).
        var setup = MacScreenDeviceSetupRow.none
        /// The hub's platform (nil: a record from before platforms; `glyph`, `viewable` read it).
        var platform: DevicePlatform?

        /// The row of `device`, one of the user's devices, with this Mac's access to it.
        init(_ device: HubDevice, access: MacScreenAccess, hubConnected: Bool = true, setup: MacScreenDeviceSetupRow = .none) {
            self.init(id: device.id, name: device.name, isPhone: device.platform == .ios, online: device.online,
                      macScreenShared: device.macScreenShared, access: access,
                      symbol: DeviceGlyphKind(name: device.kind)?.symbol, onlineKnown: hubConnected, setup: setup, platform: device.platform)
        }

        init(id: String, name: String, isPhone: Bool, online: Bool, macScreenShared: Bool = true,
             access: MacScreenAccess, symbol: String? = nil, onlineKnown: Bool = true, setup: MacScreenDeviceSetupRow = .none, platform: DevicePlatform? = nil) {
            self.id = id; self.name = name; self.isPhone = isPhone; self.online = online
            self.macScreenShared = macScreenShared; self.access = access; self.symbol = symbol
            self.onlineKnown = onlineKnown; self.setup = setup; self.platform = platform
        }
    }

    /// Your Devices: a note (signed out, loading, none shared) or the list.
    enum Devices: Equatable {
        case note(String)
        /// Signed out of cmux: the note, then the shared Sign In button (``SignInButton``).
        case signedOut(String)
        case list([Device])

        /// The note text this state shows (signed out or a note), or nil for the list.
        var note: String? {
            switch self {
            case let .note(text), let .signedOut(text): text
            case .list: nil
            }
        }
    }

    /// Allow Mac Screen on This Mac.
    struct Sharing: Equatable {
        var isSharing: Bool
        var busy: Bool
        var screenRecordingGranted: Bool
        var accessibilityGranted: Bool
        var session: MacScreenHubHost.Session?
        var lastError: String?
        var showFirstUse: Bool
        /// Why the switch waits: this Mac is not on the device hub yet (connecting, or why it could not). nil once
        /// it is. This Mac is drawn either way, so a person (or a probe) sees the section and the permissions while
        /// the hub reconnects, not a page with only Your Devices (chevron run 45954248647).
        var hubNote: String?

        init(isSharing: Bool, busy: Bool, screenRecordingGranted: Bool, accessibilityGranted: Bool,
             session: MacScreenHubHost.Session? = nil, lastError: String? = nil, showFirstUse: Bool = false,
             hubNote: String? = nil) {
            self.isSharing = isSharing
            self.busy = busy
            self.screenRecordingGranted = screenRecordingGranted
            self.accessibilityGranted = accessibilityGranted
            self.session = session
            self.lastError = lastError
            self.showFirstUse = showFirstUse
            self.hubNote = hubNote
        }
    }

    struct Keyboard: Equatable {
        var enabled: Bool
        var needsAccessibility: Bool
    }

    var devices: Devices?
    var sharing: Sharing?
    var keyboard: Keyboard?
    /// The type scale the rows were built at (`MacScreenType.sizes`).
    var typeSizes = MacScreenType.sizes
    /// The look of Allow Mac Screen on This Mac (Debug Settings `macScreen.sharingLook`).
    var sharingLook = MacScreenTunables.sharingLook.value
    /// The look of Your Devices (Debug Settings `macScreen.devicesLook`).
    var devicesLook = MacScreenTunables.devicesLook.value
    /// Where a classic row puts Set up cmux and Start cmux (the gallery draws each; the page draws the default).
    var setupPlacement = MacScreenSetupPlacement.standard

    /// The hosts listed, whose permission lists the page reads.
    var deviceIDs: [String] {
        guard case let .list(devices) = devices else { return [] }
        return devices.map(\.id)
    }

    /// A snapshot of given values (tests and galleries draw the page from it with `MacScreenHomeView.build`).
    init(devices: Devices? = nil, sharing: Sharing? = nil, keyboard: Keyboard? = nil, sharingLook: MacScreenSharingLook,
         devicesLook: MacScreenDevicesLook = .quiet) {
        self.devices = devices
        self.sharing = sharing
        self.keyboard = keyboard
        self.sharingLook = sharingLook
        self.devicesLook = devicesLook
    }

    /// Reads `home`'s models (under Observation, so a change of any value read here redraws the page).
    @MainActor
    init(home: MacScreenHomeView) {
        if let source = home.devices {
            if let hub = source.box.hub {
                let listed = Self.listed(hub.otherDevices)
                if listed.isEmpty {
                    devices = .note(Self.emptyNote(DeviceDiscovery.of(hub, shown: 0)))
                } else {
                    devices = .list(listed.map { device in
                        Self.device(device, access: MacScreenAccess(hub.scope(host: device.id, viewer: hub.identity.id)),
                                    hubConnected: hub.connection == .connected,
                                    setup: source.setup.row(id: device.id, isMac: device.platform != .ios, online: device.online))
                    })
                }
                // This Mac is drawn whenever signed in: before this device is registered, the switch waits and
                // says why. Gating the section on registration hid it (and its permissions) for as long as the
                // hub was unreachable (run 45954248647: socket connect timeouts, no This Mac section).
                let registered = hub.thisDevice != nil || hub.status == .ready
                let hubHost = source.hubHost
                sharing = Sharing(isSharing: hubHost.isSharing, busy: hubHost.busy || !registered,
                                  screenRecordingGranted: home.host.screenRecordingGranted,
                                  accessibilityGranted: home.host.accessibilityGranted,
                                  session: hubHost.session, lastError: hubHost.lastError,
                                  showFirstUse: Self.showsFirstUse(store: source.store, isSharing: hubHost.isSharing),
                                  hubNote: home.hubNoteShows(registered: registered, status: hub.status)
                                      ? Self.hubNote(hub.status) : nil)
            } else {
                devices = source.box.startupMessage.map(Devices.note) ?? Self.setupDevices(configured: source.box.configured,
                                                                                               restoring: source.box.restoring || source.box.connecting)
            }
        }
        if let shortcuts = home.systemShortcuts {
            keyboard = Keyboard(enabled: shortcuts.enabled, needsAccessibility: shortcuts.needsAccessibility)
        }
    }

    /// What Your Devices says with no row to list (`DeviceDiscovery`, Rust's rule): "none" only after a
    /// device-list read succeeded; before it, loading; a failure says why, never "none" (ask-6a79af928f).
    static func emptyNote(_ discovery: DeviceDiscovery) -> String {
        switch discovery {
        case .noDevices:
            return L.t("macScreen.home.noSharedDevices", "Turn on Allow Mac Screen on another Mac to connect to it here.")
        case .list, .finding:
            return L.t("macScreen.home.devicesLoading", "Loading your devices…")
        case let .failed(reason, detail):
            return reason.words(detail: detail)
        }
    }

    /// The hold on "Connecting this Mac to the device hub…": a join that lands under ``NoticeTiming/connectionQuiet``
    /// says nothing; a failure (its own words, `thisMacHubFailed`) shows at once.
    @MainActor
    static func hubJoiningHold() -> QuietHold {
        QuietHold(owner: "macScreen.home.hubJoining", delay: NoticeTiming.connectionQuiet)
    }

    /// What This Mac says while this device is not on the hub yet: connecting, or why it could not register.
    static func hubNote(_ status: DeviceHub.Status) -> String {
        if case let .failed(reason) = status {
            return L.t("macScreen.home.thisMacHubFailed", "This Mac could not reach the device hub: \(reason). cmux keeps trying.")
        }
        return L.t("macScreen.home.thisMacJoining", "Connecting this Mac to the device hub…")
    }

    /// One hub device as the page shows it.
    static func device(_ device: HubDevice, access: MacScreenAccess, hubConnected: Bool,
                       setup: MacScreenDeviceSetupRow = .none) -> Device {
        Device(device, access: access, hubConnected: hubConnected, setup: setup)
    }

    /// Whether the page opens with the first-use steps: until this Mac has shared or viewed once.
    @MainActor
    static func showsFirstUse(store: MacScreenStore, isSharing: Bool) -> Bool {
        !store.hasUsedBefore && !isSharing
    }

    /// The devices the page lists: every other Mac, online or not, sharing or not, so the page can say how to
    /// reach it; a phone only when it shares, since its row could only say to turn on what a phone cannot.
    static func listed(_ devices: [HubDevice]) -> [HubDevice] {
        devices.filter { $0.platform != .ios || $0.macScreenShared }
    }

    /// What the home page says while Mac Screen cannot work: it needs a
    /// signed-in cmux account, and a DEV build's Device Hub Address override
    /// (Settings › Development) must be valid when set. While the saved
    /// sign-in restores, it is loading: neither signed out nor a bad address.
    static func setupDevices(configured: Bool, restoring: Bool = false) -> Devices {
        guard configured else {
            return .note(L.t("macScreen.home.invalidHubAddress", "Mac Screen works through the device hub. The Device Hub Address in Settings › Development is not a valid web address; fix it, or clear it to use the built-in hub."))
        }
        if restoring { return .note(L.t("macScreen.home.devicesLoading", "Loading your devices…")) }
        return .signedOut(L.t("macScreen.home.devicesSignIn", "Sign in to cmux to see your other Macs here."))
    }
}

/// Why Your Devices (and Settings › Devices) cannot list, in words: the reason, then the hub's own words.
extension DeviceDiscovery.Reason {
    func words(detail: String?) -> String {
        let text = switch self {
        case .hub, .connection, .replaced:
            L.t("macScreen.home.listFailed.hub", "Can’t reach the device hub, so your other Macs can’t be listed yet. cmux keeps trying.")
        case .list:
            L.t("macScreen.home.listFailed.list", "Couldn’t load your devices. cmux tries again when the hub reconnects.")
        case .removed, .signedOut:
            L.t("devices.status.removed", "This Mac left your devices.")
        }
        guard let detail, !detail.isEmpty else { return text }
        return text + " (" + detail + ")"
    }
}
