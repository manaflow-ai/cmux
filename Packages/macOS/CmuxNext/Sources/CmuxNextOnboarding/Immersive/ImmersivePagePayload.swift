import CmuxNextDesign
import CmuxNextSettings
import Foundation

nonisolated struct ImmersivePagePayload: Encodable, Equatable {
    nonisolated struct SafeInsets: Encodable, Equatable, Sendable {
        var top: Double
        var bottom: Double
        var left: Double
        var right: Double
    }

    nonisolated struct RectBox: Encodable, Equatable, Sendable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    nonisolated struct DensityItem: Encodable, Equatable, Sendable {
        var id: String
        var name: String
    }

    nonisolated struct ChromeStyleItem: Encodable, Equatable, Sendable {
        /// Match the three first-run previews in AppearanceStep. Classic is available in Settings.
        static let setupChoices: [Self] = [
            .init(id: ChromeStyle.flat.rawValue, name: "Flat"),
            .init(id: ChromeStyle.shell.rawValue, name: "Shell"),
            .init(id: ChromeStyle.connectedTabSheet.rawValue, name: "Tab sheet"),
        ]

        var id: String
        var name: String
    }

    nonisolated struct BackdropItem: Encodable, Equatable, Sendable {
        var id: String?
        var name: String
        var preview: String?
    }

    nonisolated struct CueItem: Encodable, Equatable, Sendable {
        var id: String
        var label: String
    }

    nonisolated struct StageItem: Encodable, Equatable, Sendable {
        var stageIndex: Int
        var label: String
    }

    nonisolated struct LanguageItem: Encodable, Equatable, Sendable {
        var id: String
        var name: String
    }

    var immersive: Bool
    var surface: String
    var stage: String
    var stageIndex: Int
    var isExpandingFromSplash: Bool
    var splashRealWindowReady: Bool
    var splashAudioReady: Bool
    /// Intro cues the app plays from the timeline in `splashIntroMounted`; the page sends no `playCue` for them.
    var splashNativeCues: [String]
    /// The opening terminal plays the intro's first part now: the page's stage stays clear until it joins.
    var splashLeadIn: Bool
    var beat: Int
    var tourCounter: String
    var tourTitle: String
    var tourSubtitle: String
    var tourStatusHint: String?
    var tourInteractiveComplete: Bool
    var tourAutoAdvance: Bool
    var isCurrentBeatGated: Bool
    var nextRequiredShortcutID: String?
    var missingRequirementHint: String?
    var nudgeToken: Int
    var nudgeMessage: String?
    var isMuted: Bool
    var safeInsets: SafeInsets
    var showcaseRect: RectBox
    var splashWindowRect: RectBox
    var splashSidebarWidth: Double
    var splashSidebarMetrics: SplashSidebarMetrics?
    var splashTabBarHeight: Double
    var windowSurfaceColor: String
    var memberName: String
    var detectedAgentCount: Int
    var appIcon: String?
    var computerUseIcon: String?
    var splashReplayNonce: Int
    var agents: OnboardingPageState.Agents?
    var signInAccounts: JSONValue
    var signInReadiness: JSONValue
    var launchAtLogin: Bool
    var accessibilityGranted: Bool
    var screenRecordingGranted: Bool
    var allPermissionsGranted: Bool
    var importer: OnboardingPageState.Importer?
    var importerCanStart: Bool
    var importerFlowProgress: Double?
    var classicImport: ImmersiveClassicImportPayload?
    var workStyle: String
    var chromeStyle: String
    var chromeStyles: [ChromeStyleItem]
    var density: String
    var densities: [DensityItem]
    var textSize: Double?
    var background: String?
    var backgrounds: [BackdropItem]
    var cues: [CueItem]
    var completedShortcuts: [String]
    var featureFlags: OnboardingFeatureFlags
    var activeStages: [StageItem]
    var mobileQRDataURI: String?
    var mobileQRURL: String
    var isSignedInToCmux: Bool
    var handoffWait: OnboardingHandoffWait?
    var language: String
    var languageLabel: String
    var languages: [LanguageItem]
}
