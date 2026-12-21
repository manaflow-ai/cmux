import Foundation
import Observation

/// The link transport (PROTOCOL.md "Transport switch", verify/hybrid-link.md).
/// WireGuard (the default) carries the link and opens a WebRTC media session
/// beside it for browser video; WebRTC carries everything on one peer
/// connection. Tailscale Only rides the person's own tailnet through the
/// Tailscale app's VPN, and the built-in WireGuard never runs (PROTOCOL.md
/// "Tailscale-only links"). The picker lists WireGuard first.
///
/// What the person reads calls the WireGuard transport "Built-in" (Settings > Connection), never
/// WireGuard, VPN or tunnel: App Review read that vocabulary as a system VPN (Aziz 2026-12-05,
/// "something else that makes sense and balances between obscurity and truthfulness"). It is the
/// connection built into cmux, as against the Tailscale app's; whether it is direct or relayed
/// is the Connection page's Status section, so the name says neither.
public enum TransportKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case wireguard
    case webrtc
    case tailscale

    public var id: String { rawValue }

    /// The short name (the Settings root's value, the status line).
    public var title: String {
        switch self {
        case .webrtc: "WebRTC only"
        case .wireguard: String(localized: "mobile.transport.builtIn", defaultValue: "Built-in", bundle: .module)
        case .tailscale: "Tailscale only"
        }
    }

    /// The Connection page's row title.
    public var pickerTitle: String {
        switch self {
        case .webrtc: String(localized: "WebRTC only")
        case .wireguard: String(localized: "mobile.transport.builtIn.recommended", defaultValue: "Built-in (recommended)", bundle: .module)
        case .tailscale: String(localized: "Tailscale only")
        }
    }

    /// The Connection page's second line under the row title.
    public var pickerDetail: String? {
        switch self {
        case .tailscale: String(localized: "mobile.transport.tailscale.detail",
                                defaultValue: "Use your tailnet through the Tailscale app. The built-in connection stays off.",
                                bundle: .module)
        case .webrtc, .wireguard: nil
        }
    }

    /// The Settings root's value with the Developer dial policies that apply
    /// to this transport: Block UDP is a WireGuard policy (WebRTC ignores it,
    /// PROTOCOL.md "Transport switch"), Relay only applies to both.
    public func settingsValue(blockUDP: Bool, relayOnly: Bool) -> String {
        if blockUDP, self == .wireguard { return "\(title), UDP blocked" }
        // Tailscale only uses no relay: the developer dial policies do not apply.
        if relayOnly, self != .tailscale { return "\(title), relay only" }
        return title
    }

    /// The transport of an install with no saved choice.
    public static let fallback: TransportKind = .wireguard
}

/// The system notification permission as Settings shows it.
public enum NotificationPermission: Sendable, Equatable {
    case notDetermined, on, off

    /// "On", "Off" or "Not set" (the Notifications page's permission row).
    public var title: String {
        switch self {
        case .on: "On"
        case .off: "Off"
        case .notDetermined: "Not set"
        }
    }

    /// The Settings root's trailing value for Notifications. A build without
    /// push gets only Chief's local alerts, so "On" there reads "Chief only".
    public func rootValue(push: Bool) -> String {
        guard !push, self == .on else { return title }
        return "Chief only"
    }
}

/// App appearance override.
/// Settings → Notifications: which Mac events reach this phone (PROTOCOL.md
/// "Push notifications", `kinds`).
public enum NotificationLevel: String, CaseIterable, Identifiable, Sendable, Codable {
    /// Questions and permissions.
    case needed
    /// Those, finished turns and Chief (the default).
    case neededAndFinished
    /// Those, errors and terminal notifications.
    case everything

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .needed: String(localized: "Only when I'm needed")
        case .neededAndFinished: String(localized: "Needed and finished")
        case .everything: String(localized: "Everything")
        }
    }

    public var detail: String {
        switch self {
        case .needed: String(localized: "Questions and permission requests.")
        case .neededAndFinished: String(localized: "Also finished tasks and Chief's replies.")
        case .everything: String(localized: "Also errors and notifications from programs in your terminals.")
        }
    }

    /// The event kinds the phone registers for.
    public var kinds: [String] {
        switch self {
        case .needed: ["question", "permission"]
        case .neededAndFinished: ["question", "permission", "completed", "chief"]
        case .everything: ["question", "permission", "completed", "chief", "failed", "terminal"]
        }
    }
}

public enum AppearanceMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case light, dark, system

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "System"
        }
    }
}

/// What to do with text sent while an agent is still working.
public enum FollowUpBehavior: String, CaseIterable, Identifiable, Sendable, Codable {
    case queue, steer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .queue: "Queue"
        case .steer: "Steer"
        }
    }
}

/// Settings → Browser → Open New Pages: where a browser page of a linked Mac shows, the
/// phone's own web view or the Mac's browser streamed. It places every browser tab, the
/// ones already open too, and places them again when it changes (`NativeBrowserTabs`,
/// `BrowserPagePlacement`); a tab the person switched with Open on iPhone / Mirror from Mac
/// (or browsed on the phone) keeps their choice, that tab only. Automatic by default
/// (Aziz, 2026-12-17; Always on iPhone from 2026-12-04): a public page loads in this iPhone's
/// own browser, a sign-in site or private host streams from the Mac, and a page on the phone
/// can bring the Mac's sign-in for its site when the person allows it (`MacSignIns`).
public enum BrowserOpenDefault: String, CaseIterable, Identifiable, Sendable, Codable {
    /// The page's kind decides: a public web page or an HTML file opens on the phone; a
    /// sign-in site, a private host or a Mac-only page streams from the Mac.
    case automatic
    /// On the phone whenever the phone can load it at all.
    case phone
    /// Always the Mac's browser, streamed (how every page opened before this setting).
    case stream

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .phone: String(localized: "Always on iPhone")
        case .stream: String(localized: "Always Stream from Mac")
        }
    }

    /// The Settings root's short value.
    public var shortTitle: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .phone: String(localized: "On iPhone")
        case .stream: String(localized: "Stream")
        }
    }

    public static let defaultsKey = "cmuxMobile.settings.browserOpenDefault"
    /// An install that never chose: Automatic (Aziz, 2026-12-17). Pages the phone can never load
    /// (the Mac's `file:` and `chrome:` pages, an unforwarded `localhost`) still stream under every
    /// choice. Nothing saves a choice the person didn't make (`SettingsStore` reads the key without
    /// writing it), so an install that never chose follows this, and one that picked Always on iPhone
    /// or Stream keeps its pick.
    public static let fallback: BrowserOpenDefault = .automatic

    /// The saved choice (a launch argument `-cmuxMobile.settings.browserOpenDefault phone` too).
    public static func current(_ defaults: UserDefaults = .standard) -> BrowserOpenDefault {
        defaults.string(forKey: defaultsKey).flatMap(BrowserOpenDefault.init(rawValue:)) ?? fallback
    }
}

/// Settings → Transport → Ultra mode: repair data sent with each group of
/// datagrams so a lost one is rebuilt instead of waiting on a resend.
public enum UltraConnection: String, CaseIterable, Identifiable, Sendable, Codable {
    case off, auto, always

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "Off"
        case .auto: "Auto"
        case .always: "Always"
        }
    }
}

/// Device-local preferences (SPEC section 9), persisted in `UserDefaults`.
@MainActor
@Observable
public final class SettingsStore {
    @ObservationIgnored private let defaults: UserDefaults

    public var transport: TransportKind { didSet { save(transport.rawValue, "transport") } }

    /// The WebRTC switch flipped off while WebRTC was chosen: back to ``TransportKind/fallback``.
    public func refreshOfferedTransport() {
        let offered = transport.offeredOrFallback(in: defaults)
        if offered != transport { transport = offered }
    }
    public var appearance: AppearanceMode { didSet { save(appearance.rawValue, "appearance") } }
    /// Read by `CmuxMobileHaptics` through the same key.
    public var hapticsEnabled: Bool { didSet { save(hapticsEnabled, "hapticsEnabled") } }
    /// Read by the terminal (`CmuxMobilePreferences.terminalFontSize`) through the same key.
    public var terminalFontSize: Int { didSet { save(terminalFontSize, "terminalFontSize") } }
    /// Read by the agent composer (`CmuxMobilePreferences`) through the same key.
    public var dismissKeyboardAfterSend: Bool { didSet { save(dismissKeyboardAfterSend, "dismissKeyboardAfterSend") } }
    /// Read by the agent composer: Steer sends a message typed while the
    /// agent works as acpmux `steer`, Queue sends it after the turn.
    public var followUp: FollowUpBehavior { didSet { save(followUp.rawValue, "followUp") } }
    /// What the Workspaces list's composer starts: an agent chat (the default; Aziz, 2026-12-15:
    /// "the composer should be for GUI specifically") or the agent's CLI in a terminal. Read by
    /// `InlineTaskComposer` through the same key (`newTaskLaunchKey`).
    public var newTaskLaunch: TaskLaunch { didSet { save(newTaskLaunch.rawValue, "newTaskLaunch") } }
    public static let newTaskLaunchKey = "cmuxMobile.settings.newTaskLaunch"
    /// Read by code cards, edit previews and the diff viewer.
    public var wrapCode: Bool { didSet { save(wrapCode, "wrapCode") } }
    /// Read by the terminal key bar.
    public var keyClicks: Bool { didSet { save(keyClicks, "keyClicks") } }
    /// Read by the terminal composer (`CmuxMobilePreferences.terminalJumpToBottom`).
    public var terminalJumpToBottom: Bool { didSet { save(terminalJumpToBottom, "terminalJumpToBottom") } }
    /// Read by the terminal (`CmuxMobilePreferences.predictiveEcho`) through the same key. Off by
    /// default (``defaultPredictiveEcho``).
    public var predictiveEcho: Bool { didSet { save(predictiveEcho, "predictiveEcho") } }
    /// Settings → Browser → Open New Pages. Read by the workspace tabs
    /// (`BrowserOpenDefault.current`) through the same key; a change moves the open tabs at once.
    public var browserOpenDefault: BrowserOpenDefault { didSet { save(browserOpenDefault.rawValue, "browserOpenDefault") } }
    /// Read at each WireGuard dial (`FFIMacLinkDialer`) through the same key. Auto by default:
    /// Rust sends repair data only after it sees loss, capped while the network is cellular.
    public var ultra: UltraConnection { didSet { save(ultra.rawValue, "ultra") } }
    /// Settings → Transport → Align Keepalives (off by default): every keepalive goes out on
    /// one 10 s beat. Read by the dial and by the app's timers (`KeepaliveBeat`) through the same key.
    public var alignKeepalives: Bool { didSet { save(alignKeepalives, "alignKeepalives") } }
    /// Settings → Transport → Fall Back to WireGuard (off by default): with Tailscale only, a dial
    /// that finds Tailscale off (on the iPhone or the Mac) uses the built-in WireGuard instead of
    /// failing. Read at each dial (`TailscaleOnly.fallsBack`) through the same key.
    public var tailscaleFallback: Bool { didSet { save(tailscaleFallback, "tailscaleFallback") } }
    /// Settings → Transport → Agent CLI Screen Changes (off by default): agent CLI terminals
    /// come as cell deltas (`agent-cli-hybrid-v1`). Read at each terminal attach.
    public var agentCLIHybrid: Bool { didSet { save(agentCLIHybrid, "agentCLIHybrid") } }
    public var notifyLevel: NotificationLevel { didSet { save(notifyLevel.rawValue, "notifyLevel") } }
    /// Macs whose notifications are off (their device ids).
    public private(set) var notifyMutedMacs: [String] { didSet { save(notifyMutedMacs, "notifyMutedMacs") } }
    /// Show previews: off, the lock screen shows only the kind and the Mac.
    public var notifyPreviews: Bool { didSet { save(notifyPreviews, "notifyPreviews") } }
    /// Settings → Notifications → Live Activities (off until the person turns it on): agents at work and their asks on the
    /// Lock Screen and in the Dynamic Island, one activity per Mac (`MacActivityController`).
    public var liveActivities: Bool { didSet { save(liveActivities, "liveActivities") } }
    public var requireFaceID: Bool { didSet { save(requireFaceID, "requireFaceID") } }
    /// Workspaces shows one line per workspace (the Mac's Compact Workspace List); read by the
    /// list through `CmuxMobilePreferences.Key.compactWorkspaceList`.
    public var compactWorkspaceList: Bool { didSet { save(compactWorkspaceList, "compactWorkspaceList") } }
    /// Settings → Horizontal Tabs (on by default in this dogfood lane); read by the workspace screen
    /// through `CmuxMobilePreferences.Key.horizontalTabs`.
    public var horizontalTabs: Bool { didSet { save(horizontalTabs, "horizontalTabs") } }

    /// The terminal's key row zooms by writing the font size directly.
    @ObservationIgnored private var defaultsObserver: (any NSObjectProtocol)?

    /// The key row's zoom keys changed the size: show it (no write back).
    private func reloadTerminalFontSize() {
        let stored = defaults.object(forKey: "cmuxMobile.settings.terminalFontSize") as? Int ?? Self.defaultTerminalFontSize
        if stored != terminalFontSize { terminalFontSize = stored }
        // A chat's Toggle Prompt Queueing writes the same key (`CmuxMobilePreferences.setQueueing`).
        let followUp = defaults.string(forKey: "cmuxMobile.settings.followUp").flatMap(FollowUpBehavior.init(rawValue:)) ?? .queue
        if followUp != self.followUp { self.followUp = followUp }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func string(_ key: String) -> String? { defaults.string(forKey: "cmuxMobile.settings.\(key)") }
        func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: "cmuxMobile.settings.\(key)") as? Bool ?? fallback }
        // A saved choice stays; an install that never chose gets WireGuard
        // (it used to get WebRTC; verify/hybrid-link.md).
        // A WebRTC choice saved before v1 hid it (UnfinishedFeature.webrtcTransport) dials WireGuard.
        transport = (string("transport").flatMap(TransportKind.init(rawValue:)) ?? .fallback).offeredOrFallback(in: defaults)
        appearance = string("appearance").flatMap(AppearanceMode.init(rawValue:)) ?? .system
        hapticsEnabled = bool("hapticsEnabled", true)
        terminalFontSize = defaults.object(forKey: "cmuxMobile.settings.terminalFontSize") as? Int ?? Self.defaultTerminalFontSize
        dismissKeyboardAfterSend = bool("dismissKeyboardAfterSend", true)
        followUp = string("followUp").flatMap(FollowUpBehavior.init(rawValue:)) ?? .queue
        newTaskLaunch = string("newTaskLaunch").flatMap(TaskLaunch.init(rawValue:)) ?? .chat
        wrapCode = bool("wrapCode", false)
        keyClicks = bool("keyClicks", true)
        // `bool(forKey:)` also reads a launch argument's "NO"/"YES" string
        // (CmuxMobilePreferences.terminalJumpToBottom reads the key the same way).
        terminalJumpToBottom = defaults.object(forKey: "cmuxMobile.settings.terminalJumpToBottom") == nil
            ? true : defaults.bool(forKey: "cmuxMobile.settings.terminalJumpToBottom")
        predictiveEcho = bool("predictiveEcho", Self.defaultPredictiveEcho)
        browserOpenDefault = string("browserOpenDefault").flatMap(BrowserOpenDefault.init(rawValue:)) ?? BrowserOpenDefault.fallback
        // The earlier "Ultra mode on cellular" switch: on reads as Always.
        let ultra = string("ultra").flatMap(UltraConnection.init(rawValue:))
            ?? (bool("ultraOnCellular", false) ? .always : .auto)
        self.ultra = ultra
        // Saved now: the dial reads this key, and the earlier switch is retired below.
        defaults.set(ultra.rawValue, forKey: "cmuxMobile.settings.ultra")
        alignKeepalives = bool("alignKeepalives", false)
        tailscaleFallback = bool("tailscaleFallback", false)
        agentCLIHybrid = bool("agentCLIHybrid", false)
        // The earlier three switches: Finished off reads as "Only when I'm needed".
        let level = string("notifyLevel").flatMap(NotificationLevel.init(rawValue:))
            ?? (bool("notifyFinished", true) ? .neededAndFinished : .needed)
        notifyLevel = level
        // Saved now: the earlier switches are retired below.
        defaults.set(level.rawValue, forKey: "cmuxMobile.settings.notifyLevel")
        notifyMutedMacs = defaults.stringArray(forKey: "cmuxMobile.settings.notifyMutedMacs") ?? []
        notifyPreviews = bool("notifyPreviews", true)
        liveActivities = bool("liveActivities", false)
        requireFaceID = bool("requireFaceID", false)
        compactWorkspaceList = bool("compactWorkspaceList", false)
        horizontalTabs = defaults.object(forKey: "cmuxMobile.settings.horizontalTabs") == nil
            ? true : defaults.bool(forKey: "cmuxMobile.settings.horizontalTabs")
        #if canImport(Darwin)
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadTerminalFontSize() }
        }
        #else
        // swift-corelibs-foundation posts to `queue: .main` and waits for it, which deadlocks a post from the
        // main actor (the Linux test build): deliver on the posting thread, hopping to main from elsewhere.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
            guard Thread.isMainThread else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.reloadTerminalFontSize() } }
                return
            }
            MainActor.assumeIsolated { self?.reloadTerminalFontSize() }
        }
        #endif
        // Retired settings that never took effect (a terminal theme the phone
        // cannot read from the Mac, and a connection-details switch).
        for key in Self.retiredKeys { defaults.removeObject(forKey: "cmuxMobile.settings.\(key)") }
    }

    static let retiredKeys = ["showConnectionDetails", "terminalTheme", "notifyQuestions", "notifyFinished", "notifyErrors", "ultraOnCellular"]

    /// Whether this Mac's notifications are on.
    public func notifies(macID: String) -> Bool { !notifyMutedMacs.contains(macID) }

    /// Turns one Mac's notifications on or off.
    public func setNotifications(macID: String, on: Bool) {
        if on {
            notifyMutedMacs.removeAll { $0 == macID }
        } else if !notifyMutedMacs.contains(macID) {
            notifyMutedMacs.append(macID)
        }
    }

    /// The terminal's built-in size (`CmuxMobilePreferences.defaultTerminalFontSize`).
    public static let defaultTerminalFontSize = 12

    /// Predictive echo is off until the person turns it on (`CmuxMobilePreferences.defaultPredictiveEcho`,
    /// which the terminal reads; this module does not link it, and a test holds the two equal).
    public static let defaultPredictiveEcho = false

    private func save(_ value: Any, _ key: String) {
        defaults.set(value, forKey: "cmuxMobile.settings.\(key)")
    }
}
