import Foundation

/// Features the iPhone app carries but does not show yet, because they are not finished (Aziz,
/// 2026-12-03: "let's hide screen sharing from the ios app, since it's not fully fleshed out. same
/// for launch claude teams and launch codex teams."), and five more for v1 the same day: Chief
/// calls, WebRTC in the transport picker, Match Mac theme, Settings' Long-Press Menus and what
/// was left of Screen Sharing in Settings. Then voice mode (I56: "hide voice mode from the iOS
/// app, including the audio button to the right of the agent GUI composer").
///
/// The code stays. Each feature has one gate, read here and nowhere else:
///
/// - ``screenSharing``: the shell builds no `ScreenSharingService` while it is off
///   (`ShellModel.attachScreenSharing`), so Settings > Screen Sharing, a workspace's
///   + › Screen Sharing, its sheet and its tab all go (each draws only with the service), and
///   nothing reaches the device hub.
/// - ``claudeTeams`` and ``codexTeams``: the workspace + menu lists only the offered ones
///   (``AgentTeamsLaunch/offered(in:)``) and `WorkspaceTabsSource.launchAgentTeams` refuses the rest.
/// - ``chiefCalls``: `ChiefCallLauncher.call` starts nothing (so no call asks for the microphone);
///   Home's Call Chief, Chief info's Call, Settings > Chief Calls and the Call Chief App Shortcut go.
/// - ``webrtcTransport``: the Transport page lists WireGuard and Tailscale only
///   (``TransportKind/offered(in:)``); a saved WebRTC choice reads as ``TransportKind/fallback``.
/// - ``matchMacTheme``: Settings > Appearance has no Match Mac theme switch.
/// - ``longPressMenus``: Settings has no Long-Press Menus page and no long-press menu of its own
///   (Devices keeps its swipe to remove), and items hidden there show again
///   (`CmuxMobileMenuCustomization.applies`, which reads this switch's key).
/// - ``voice``: the shell installs no voice mode (`AgentVoiceMode.install(accountID: nil)`), so the
///   agent chat and terminal composers draw no voice button (an empty chat composer shows no button
///   at its end; the send arrow comes with a draft) and no voice bar can start; the Record Voice
///   Note for Chief App Shortcut goes too. Its OpenAI key lives on Settings > Chief Calls, which
///   shows while this or ``chiefCalls`` is on.
/// - ``voiceControl``: Chief's voice mode, which moves around the app and never speaks (`VoiceControl`):
///   the shell installs no navigator, and Chief's "…" menu and the App Shortcut do not list it.
///
/// Release builds (TestFlight, App Store) use ``releaseEnabled`` and ignore the switches. DEV
/// builds (DEBUG: Debug and Demo) read one developer switch per feature, `devswitch.features.<name>`
/// (``DevSwitches/all``), `off` by default, so the team can turn one on in Settings > Developer >
/// Switches, a `cmux-dev://switch?name=features.screenSharing&value=on` link, or
/// `-devswitch.features.screenSharing on` at launch. Same shape as `BillingGate`.
public enum UnfinishedFeature: String, CaseIterable, Sendable {
    case screenSharing
    case claudeTeams
    case codexTeams
    case chiefCalls
    case webrtcTransport
    case matchMacTheme
    case longPressMenus
    case voice
    case voiceControl

    /// The one decision for Release builds: every one of these is off for v1.
    public var releaseEnabled: Bool { false }

    /// The developer switch's name: `features.<case>`.
    public var switchName: String { "features.\(rawValue)" }

    /// The `UserDefaults` key the switch lives under (`devswitch.features.<case>`).
    public var switchKey: String { DevSwitches.key(switchName) }

    /// Whether this build is a developer build, where the switches apply. Release builds ignore them.
    #if DEBUG
    public static let readsDevSwitch = true
    #else
    public static let readsDevSwitch = false
    #endif

    /// Whether the feature shows in this process now.
    public func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(stored: defaults.string(forKey: switchKey))
    }

    /// The decision, pure: a Release build always ``releaseEnabled``; a developer build the
    /// switch's `on` or `off`, and ``releaseEnabled`` for no or an unknown value.
    public func isEnabled(stored: String?, readsDevSwitch: Bool = UnfinishedFeature.readsDevSwitch) -> Bool {
        guard readsDevSwitch else { return releaseEnabled }
        switch stored {
        case "on": return true
        case "off": return false
        default: return releaseEnabled
        }
    }
}

extension AgentTeamsLaunch {
    /// The gate this launch is behind.
    public var feature: UnfinishedFeature {
        switch self {
        case .claude: .claudeTeams
        case .codex: .codexTeams
        }
    }

    /// The launches this build offers now (none in Release for v1).
    public static func offered(in defaults: UserDefaults = .standard) -> [AgentTeamsLaunch] {
        allCases.filter { $0.feature.isEnabled(in: defaults) }
    }
}

extension TransportKind {
    /// The transports the picker lists in this build now: WebRTC only while ``UnfinishedFeature/webrtcTransport`` shows.
    public static func offered(in defaults: UserDefaults = .standard) -> [TransportKind] {
        allCases.filter { $0 != .webrtc || UnfinishedFeature.webrtcTransport.isEnabled(in: defaults) }
    }

    /// This choice if the build offers it, else ``fallback`` (a WebRTC choice saved before v1 hid it).
    public func offeredOrFallback(in defaults: UserDefaults = .standard) -> TransportKind {
        TransportKind.offered(in: defaults).contains(self) ? self : .fallback
    }
}
