import Foundation

/// Features the iPhone app carries but does not show yet, because they are not finished (Aziz,
/// 2026-12-03: "let's hide screen sharing from the ios app, since it's not fully fleshed out. same
/// for launch claude teams and launch codex teams.").
///
/// The code stays. Each feature has one gate, read here and nowhere else:
///
/// - ``screenSharing``: the shell builds no `ScreenSharingService` while it is off
///   (`ShellModel.attachScreenSharing`), so Settings > Screen Sharing, a workspace's
///   + › Screen Sharing, its sheet and its tab all go (each draws only with the service), and
///   nothing reaches the device hub.
/// - ``claudeTeams`` and ``codexTeams``: the workspace + menu lists only the offered ones
///   (``AgentTeamsLaunch/offered(in:)``) and `WorkspaceTabsSource.launchAgentTeams` refuses the rest.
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
