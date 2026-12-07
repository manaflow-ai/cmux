public import AppKit
import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation
import ImageIO
public import Observation
import ServiceManagement

/// Host seam that lets `CmuxNextOnboarding` orchestrate the REAL cmux app window
/// without introducing a circular dependency from `CmuxNextOnboarding` to `CmuxNextApp`.
@MainActor
public protocol ImmersiveOnboardingHost: AnyObject {
    /// Returns the real cmux `NSWindow` to feature on center stage.
    func realAppWindow() -> NSWindow?
    /// Current width in points of the real cmux sidebar so the spotlight mask aligns 1:1 with the divider.
    func sidebarWidth() -> CGFloat
    func splashSidebarMetrics() -> SplashSidebarMetrics?
    /// Exact rect of the Beat 4 target workspace row (`checkout-api`) in the real app window's
    /// bottom-left AppKit coordinates, queried live from `SidebarRowAnchor`.
    func beat4TargetRowRectInWindow() -> NSRect?
    /// Sweeps any leftover demo workspaces and prepares Beat 1 (`webapp` clean chat replay).
    /// Invokes `onCompleted` once every character and animation in Beat 1 has finished rendering.
    func runTourBeat1(onCompleted: (@MainActor () -> Void)?) async
    /// Stays on `webapp` for Beat 2 (`⌘D` -> `⇧⌘L` -> any website -> `⇧⌘D` -> `⌃` terminal) and reports real
    /// state transitions regardless of whether triggered by keyboard shortcuts, menus, or HUD pills.
    func runTourBeat2(onStepCompleted: @escaping @MainActor (String) -> Void) async
    /// Stays on `webapp` for Beat 3: live-types `@browser-use ...` and drives `localhost:5173`, then
    /// flows straight into `@computer-use calculate 1283 × 213 in Calculator` and settles chat + chimes.
    func runTourBeat3(
        onKeystroke: @escaping @MainActor () -> Void,
        onReturn: @escaping @MainActor () -> Void,
        onClick: @escaping @MainActor () -> Void,
        runCalculatorDemo: @escaping @MainActor () async -> Bool,
        onCompleted: @escaping @MainActor () -> Void
    ) async
    /// Stays on `webapp`, fires a real daemon notification on `checkout-api`, watches for the user to
    /// click `checkout-api` in the sidebar, then opens `checkout-api`'s 3-pane backend layout.
    func runTourBeat4(onUserJumped: @escaping @MainActor () -> Void) async
    /// Stops any active in-flight Tour demo animations (e.g., Beat 3 cursor) without closing workspaces.
    func stopTourDemos()
    /// Swaps a blank New Tab composer tab to a real terminal tab (and back) live behind `Make cmux yours`
    /// when the user toggles between `Agents First` and `Terminal First`.
    func previewWorkStyle(_ style: WorkStyle)
    /// Hides or restores the live background `New Tab` composer view while `Make cmux yours` is shown so
    /// composer text never leaks around the centered modal while Background, Density, and chrome stay crisp.
    func setPersonalizeBackgroundComposerHidden(_ hidden: Bool)
    /// Atomically sweeps every demo workspace and restores the user's original workspace selection.
    func cleanupTourWorkspaces() async
    /// Runs a real cmux shortcut action (`splitRight`, `splitDown`, `openBrowser`) in the real window.
    func performTourShortcut(_ actionID: String)
    /// Returns the live `OnboardingModel` wired to real `AppOnboardingServices` and `FirstRunChoicesSource`.
    func makeOnboardingModel() -> OnboardingModel
    /// Optional agent icon renderer from `AgentSignInSource`.
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage?
    /// Called once when the immersive onboarding closes.
    func onboardingDidFinish(completed: Bool)
    /// Enables or disables native cmux onboarding action lock on `ActionRegistry` so menus, toolbars,
    /// sidebar buttons (Search, Settings, Account, `+`), palette, and destructive or out-of-step
    /// shortcuts cannot fire during onboarding.
    func setOnboardingActionLock(active: Bool, allowedActionIDs: Set<String>, onBlockedAction: (@MainActor () -> Void)?)
    /// Pre-stages and paints all real panes (`webapp` 3-pane showcase and pre-warmed `New Tab`
    /// composers with sidebar collapsed) while the real window is at `alpha = 0` so Splash opens
    /// with zero dead time and zero workspace cut.
    func prepareSplashLivePreview() async
    /// Opens or closes cmux's real sidebar natively (using cmux's own sidebar animation when `animated`).
    func splashSetSidebarVisible(_ visible: Bool, animated: Bool)
    /// Starts Beat 1's deterministic local Agent Chat replay immediately at t = 0 ms when the user
    /// clicks Get Started, so live thinking is already moving the moment the zoom lands.
    func startTourBeat1ReplayNow()
    /// Drives the real `webapp` Agent Chat view deterministically during the Splash -> Beat 1
    /// dev scrubber (`-1` exits scrub mode, `0` = blank, `1` = prompt, `2` = Working/thinking,
    /// `3` = Read tool, `4` = Edit tool).
    func scrubSplashToBeat1(phase: Int)
    /// Runs the post-zoom Beat 1 launch sequence inside the REAL `cmux` window:
    /// opens a fresh `webapp` workspace via `⌘ N` (`onCommandN` flashes the on-screen HUD),
    /// live-types the Beat 1 prompt directly into the real centered `New Tab` composer,
    /// submits it into Agent Chat, and completes Beat 1.
    func runRealNewWorkspaceAndBeat1(
        onCommandN: @escaping @MainActor () -> Void,
        onKeystroke: @escaping @MainActor () -> Void,
        onReturn: @escaping @MainActor () -> Void,
        onCompleted: (@MainActor () -> Void)?
    ) async
    /// Runs all workspace cleanup, sidebar filter reset, composer unhiding, settings restore, and
    /// tab tidying behind the opaque backdrop BEFORE the backdrop fades out on onboarding exit.
    func prepareWindowForOnboardingExit(completed: Bool) async
    /// Metadata-only check for cmux Classic workspaces or settings available to import (never reads Classic files).
    func probeClassicImport() async -> ImmersiveClassicImportAvailability
    /// Runs the consented cmux Classic import (workspaces, groups, settings, chats) with 0...1 progress updates.
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult
}

public extension ImmersiveOnboardingHost {
    func probeClassicImport() async -> ImmersiveClassicImportAvailability { .unavailable }
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult { .nothingSaved }
    func splashSidebarMetrics() -> SplashSidebarMetrics? { nil }
    func splashSetSidebarVisible(_ visible: Bool, animated: Bool) {}
    func scrubSplashToBeat1(phase: Int) {}
    func runRealNewWorkspaceAndBeat1(
        onCommandN: @escaping @MainActor () -> Void,
        onKeystroke: @escaping @MainActor () -> Void,
        onReturn: @escaping @MainActor () -> Void,
        onCompleted: (@MainActor () -> Void)?
    ) async {
        await runTourBeat1(onCompleted: onCompleted)
    }
    func prepareWindowForOnboardingExit(completed: Bool) async {
        await cleanupTourWorkspaces()
    }
}

/// Metadata-only availability of a cmux Classic session or settings to import during onboarding.
public enum ImmersiveClassicImportAvailability: String, Sendable, Equatable {
    case unavailable
    case available
    case alreadyImported
}

/// Outcome of a consented cmux Classic import run started from immersive onboarding.
public enum ImmersiveClassicImportResult: Sendable, Equatable {
    case imported(workspaces: Int, settingsOnly: Bool, notice: String?)
    case classicRunning(notice: String?)
    case alreadyHere
    case nothingSaved
    case failed(String)

    public static func from(outcome: ClassicMigrationOutcome,
                            summaryNotice: (ClassicImportSummary) -> String,
                            settingsComplete: String) -> (result: Self, notice: String?) {
        if outcome.decision?.reason == "classic_running" {
            return (.classicRunning(notice: outcome.notice), nil)
        }
        if !outcome.opened.isEmpty {
            let notice = summaryNotice(outcome.summary)
            return (.imported(workspaces: outcome.opened.count, settingsOnly: false, notice: notice), notice)
        }
        if outcome.summary.settingsOnly {
            return (.imported(workspaces: 0, settingsOnly: true, notice: settingsComplete), settingsComplete)
        }
        if outcome.summary.alreadyHere > 0 {
            return (.alreadyHere, nil)
        }
        if outcome.summary.leftCloudVMs || outcome.summary.leftSSH || outcome.summary.leftTabs {
            let notice = summaryNotice(outcome.summary)
            return (.imported(workspaces: 0, settingsOnly: false, notice: notice), notice)
        }
        return (.nothingSaved, nil)
    }
}

/// Live UI state of the cmux Classic import row inside Stage 4 (`Import`).
public struct ImmersiveClassicImportState: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case idle
        case checking
        case unavailable
        case available
        case alreadyImported
        case importing
        case done
        case classicRunning
        case failed
    }

    public var phase: Phase
    public var progress: Double
    public var workspaces: Int
    public var settingsOnly: Bool
    public var message: String?

    public init(
        phase: Phase = .idle,
        progress: Double = 0,
        workspaces: Int = 0,
        settingsOnly: Bool = false,
        message: String? = nil
    ) {
        self.phase = phase
        self.progress = progress
        self.workspaces = workspaces
        self.settingsOnly = settingsOnly
        self.message = message
    }
}

/// The 7 stages matching the 7 pagination dots at the bottom of the experience.
public enum ImmersiveStage: Int, CaseIterable, Sendable, Identifiable {
    case splash = 0
    case tour = 1
    case agents = 2
    case permissions = 3
    case importData = 4
    case personalize = 5
    case welcomeCard = 6

    public var id: Int { rawValue }

    public var shortLabel: String {
        switch self {
        case .splash: "Splash"
        case .tour: "Live Tour"
        case .agents: "Agents"
        case .permissions: "Permissions"
        case .importData: "Import"
        case .personalize: "Make Yours"
        case .welcomeCard: "Card"
        }
    }

    public init?(name: String) {
        switch name.lowercased() {
        case "splash", "welcome", "0": self = .splash
        case "tour", "1": self = .tour
        case "agents", "2": self = .agents
        case "permissions", "computeruse", "computer_use", "3": self = .permissions
        case "import", "importdata", "import_data", "browser", "browsers", "history", "4": self = .importData
        case "personalize", "makeityours", "make_it_yours", "look", "5": self = .personalize
        case "card", "welcomecard", "welcome_card", "finale", "6": self = .welcomeCard
        default: return nil
        }
    }
}

/// The 4 choreographed beats inside the Live Real-App Tour (Stage 2).
public enum TourBeat: Int, CaseIterable, Sendable, Identifiable {
    case chat = 1
    case shortcuts = 2
    case browser = 3
    case jumpBack = 4

    public var id: Int { rawValue }

    public var counter: String { "\(rawValue) / 4" }

    public var title: String {
        switch self {
        case .chat: "Watch your agent work."
        case .shortcuts: "Build your workspace with shortcuts."
        case .browser: "Browser Use & Computer Use."
        case .jumpBack: "Get notified when an agent finishes."
        }
    }

    public var subtitle: String {
        switch self {
        case .chat: "Live thinking, tool calls, inline diffs, and streaming answers inside one focused workspace."
        case .shortcuts: "Press ⌘D to split right, ⇧⌘L for a browser, ⇧⌘D to split down, then ⌃` for a terminal."
        case .browser: "Mention @browser-use for the built-in browser and @computer-use to drive any native Mac app."
        case .jumpBack: "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply."
        }
    }
}

/// Observable state machine driving all 6 stages, real models, gated interactive steps, audio cues,
/// and the quick-iteration Dev HUD.
@MainActor
@Observable
public final class ImmersiveOnboardingState {
    public var stage: ImmersiveStage = .splash
    public var tourBeat: TourBeat = .chat
    public var isExpandingFromSplash = false
    /// Flips true only once the REAL 3-pane `webapp` showcase window has laid out and painted
    /// all of its panes (Agent Chat, local browser, Ghostty terminal) with sidebar collapsed.
    public var isSplashRealWindowReady = false
    /// Flips true as soon as CoreAudio + bundled SFX WAVs are hot (or audio is muted/unavailable)
    /// so `SplashBezelBounceStage` starts `t = 0` with zero startup audio lag.
    public var isSplashAudioReady = false
    /// Continuous 0..1 aurora crossfade progress locked 1:1 to the 440ms Get Started optical scale.
    public var splashBackdropAuroraProgress: Double = 0
    public var tourBeatInteractiveComplete = false
    public var tourAutoAdvanceEnabled = false
    public var isMuted = false
    public var showDevBar: Bool
    public var simulatedAccessibilityGranted = false
    public var simulatedScreenRecordingGranted = false
    public var launchAtLogin = false
    /// Non-blocking check for Claude Code CLI's local `~/.claude.json` `oauthAccount` entry
    /// (since `acpmux` reports Keychain-backed Claude auth as `.unknown` until a session runs).
    public var claudeCLISignedIn = false
    public var backdropThumbnails: [String: NSImage] = [:]
    public var agentIcons: [String: NSImage] = [:]
    public var appIcon: NSImage
    public var computerUseIcon: NSImage?
    /// Incremented whenever the Splash Bezel Bounce animation should replay from frame 0.
    public var splashReplayNonce: Int = 0
    public var tourStatusHint: String?
    /// Live state of the optional cmux Classic import shown in Stage 4 (`Import`) when Classic data is detected.
    public var classicImport = ImmersiveClassicImportState()

    /// Sequential shortcuts completed during Beat 2 (`splitRight`, `splitDown`, `openBrowser`).
    public var completedShortcuts: Set<String> = []
    /// Incremented whenever the user tries to advance past a gated step before completing it.
    public var nudgeToken: Int = 0
    /// Specific actionable hint shown when a gated Continue / Return attempt is blocked.
    public var nudgeMessage: String?

    /// Safe screen insets from `NSScreen.frame` vs `NSScreen.visibleFrame`.
    public var safeTopInset: CGFloat = 38
    public var safeBottomInset: CGFloat = 78
    public var safeLeftInset: CGFloat = 0
    public var safeRightInset: CGFloat = 0

    /// Exact CSS-coordinate rect (top-left origin inside full-screen overlay) of the real cmux
    /// window during the Tour so the Splash vessel expands seamlessly into it.
    public var showcaseCSSRect: CGRect = CGRect(x: 120, y: 150, width: 1200, height: 640)
    /// Exact CSS-coordinate rect of the REAL live cmux window while featured on Splash.
    public var splashWindowCSSRect: CGRect = CGRect(x: 280, y: 210, width: 880, height: 470)
    /// Live width in points of the real cmux sidebar on Splash so the terminal cover and canvas
    /// shift align 1:1 with the native sidebar divider.
    public var splashSidebarWidth: CGFloat = 240
    /// Live `1.00x` AppKit-measured geometry of the real sidebar chrome (divider, toolbar icons,
    /// rows, typography, avatar, search icon) captured once the real window lays out.
    public var splashSidebarMetrics: SplashSidebarMetrics?
    /// Live height in points of the real cmux tab strip on Splash.
    public var splashTabBarHeight: CGFloat = 36

    @ObservationIgnored public let sound = OnboardingSoundEngine()
    @ObservationIgnored public let model: OnboardingModel
    @ObservationIgnored public weak var host: (any ImmersiveOnboardingHost)?
    @ObservationIgnored public var onStageChange: ((ImmersiveStage, TourBeat) -> Void)?
    @ObservationIgnored public var onSpotlightRefresh: (() -> Void)?
    @ObservationIgnored public var onNotificationRingShake: (() -> Void)?
    @ObservationIgnored public var onShortcutHUDFlash: ((String, String, Int) -> Void)?
    @ObservationIgnored public var onSplashPreviewReady: (() -> Void)?
    @ObservationIgnored public var onSplashWindowAlpha: ((Double, Double) -> Void)?
    @ObservationIgnored public var onSplashIntroMounted: (() -> Void)?
    @ObservationIgnored public var onSplashSidebarAnimateSync: (() -> Void)?
    @ObservationIgnored public var onBeginSplashExpansion: (() -> Void)?
    @ObservationIgnored public var onRunCalculatorDemo: (() async -> Bool)?
    @ObservationIgnored public var onScrubSplashTransition: ((Bool, Bool, Double, Double, Double, Int) -> Void)?
    @ObservationIgnored public var onRequestClose: ((Bool) -> Void)?

    @ObservationIgnored private var tourTask: Task<Void, Never>?
    @ObservationIgnored private var splashPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var expansionTask: Task<Void, Never>?
    @ObservationIgnored private var nudgeClearTask: Task<Void, Never>?
    @ObservationIgnored private var permissionWatchTask: Task<Void, Never>?
    @ObservationIgnored private var deferredWarmTask: Task<Void, Never>?
    @ObservationIgnored private var classicProbeTask: Task<Void, Never>?
    @ObservationIgnored private var classicImportTask: Task<Void, Never>?
    @ObservationIgnored private var didStartDeferredModels = false
    @ObservationIgnored private var splashPreviewStartedForCurrentLaunch = false
    @ObservationIgnored private var lastKnownAccessibility = false
    @ObservationIgnored private var lastKnownScreenRecording = false

    public static let shortcutOrder: [(id: String, keys: String, label: String)] = [
        ("splitRight", "⌘D", "Split Right"),
        ("openBrowser", "⇧⌘L", "Open Browser"),
        ("visitWebsite", "URL ↵", "Type any URL"),
        ("splitDown", "⇧⌘D", "Split Down"),
        ("newSurface", "⌃`", "Open Terminal"),
    ]

    public init(model: OnboardingModel, host: (any ImmersiveOnboardingHost)?, showDevBar: Bool) {
        self.model = model
        self.host = host
        self.showDevBar = showDevBar
        self.appIcon = NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
        self.computerUseIcon = ComputerUseAppIcon.tile
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        self.isSplashAudioReady = sound.isReadyForSplash
        sound.onSplashReadyChange = { [weak self] ready in
            guard let self, self.isSplashAudioReady != ready else { return }
            self.isSplashAudioReady = ready
        }
    }

    public var effectiveAccessibilityGranted: Bool {
        simulatedAccessibilityGranted || model.computerUse.permissions.accessibility
    }

    public var effectiveScreenRecordingGranted: Bool {
        simulatedScreenRecordingGranted || model.computerUse.permissions.screenRecording
    }

    public var allPermissionsGranted: Bool {
        effectiveAccessibilityGranted && effectiveScreenRecordingGranted
    }

    public var detectedAgentCount: Int {
        let hidden: Set<String> = ["chief", "codex-acp", "codex-app-server", "opencode-v2"]
        return model.agents.agents.filter { agent in
            let id = agent.id.lowercased()
            return !hidden.contains(id) && !id.hasSuffix("-acp") && !id.hasSuffix("-app-server") && !id.hasSuffix("-v2")
        }.count
    }

    public func isAgentSignedIn(_ agent: OnboardingAgent) -> Bool {
        if model.agents.countsAsSignedIn(agent) { return true }
        if agent.id.lowercased() == "claude", agent.installed, claudeCLISignedIn { return true }
        return false
    }

    /// Next uncompleted shortcut on Beat 2 (nil once all 5 are done).
    public var nextRequiredShortcutID: String? {
        guard stage == .tour, tourBeat == .shortcuts else { return nil }
        return Self.shortcutOrder.first { !completedShortcuts.contains($0.id) }?.id
    }

    /// Exact set of cmux `ActionID`s permitted by `ActionRegistry` right now.
    /// Scoped strictly to the single active Beat 2 sub-step so users cannot double-split
    /// (e.g. pressing ⇧⌘D again on Step 5) or trigger out-of-order shortcuts from menus or keys.
    public var allowedOnboardingActionIDs: Set<String> {
        guard stage == .tour else { return [] }
        if tourBeat == .jumpBack {
            return tourBeatInteractiveComplete ? [] : ["jumpToUnread"]
        }
        guard tourBeat == .shortcuts else { return [] }
        switch nextRequiredShortcutID {
        case "splitRight":
            return ["splitRight"]
        case "openBrowser":
            return ["openBrowser"]
        case "visitWebsite":
            return ["focusAddressBar", "browser.back", "browser.forward", "browser.reload"]
        case "splitDown":
            return ["splitDown"]
        case "newSurface":
            return ["newSurface"]
        default:
            // All 5 Beat 2 steps complete: lock the entire workspace until the user presses Continue / Enter.
            return []
        }
    }

    /// Whether the current tour beat is gated on an incomplete user action.
    public var isCurrentBeatGated: Bool {
        guard stage == .tour else { return false }
        switch tourBeat {
        case .shortcuts:
            return nextRequiredShortcutID != nil
        case .jumpBack:
            return !tourBeatInteractiveComplete
        case .browser:
            return !tourBeatInteractiveComplete
        case .chat:
            return false
        }
    }

    public var missingRequirementHint: String? {
        guard stage == .tour else { return nil }
        switch tourBeat {
        case .shortcuts:
            guard let next = Self.shortcutOrder.first(where: { !completedShortcuts.contains($0.id) }) else { return nil }
            switch next.id {
            case "splitRight": return "Press ⌘D to split right"
            case "openBrowser": return "Press ⇧⌘L to open the browser"
            case "visitWebsite": return "Type any URL in the address bar and press ↵"
            case "splitDown": return "Press ⇧⌘D to split down"
            case "newSurface": return "Press ⌃` to open a terminal"
            default: return "Complete \(next.label)"
            }
        case .jumpBack:
            return tourBeatInteractiveComplete ? nil : "Click checkout-api or press ⇧⌘U"
        case .chat, .browser:
            return nil
        }
    }

    /// Kicks off Splash real-window preparation at the very top of `present()` before
    /// overlay WebKit construction so daemon/settings/workspace prep never waits behind UI boot.
    public func prewarmSplashPreviewIfNeeded() {
        guard !splashPreviewStartedForCurrentLaunch else { return }
        splashPreviewStartedForCurrentLaunch = true
        startSplashLivePreviewCapture()
    }

    public func start(at initialStage: ImmersiveStage = .splash, beat: TourBeat = .chat) {
        sound.start()
        didStartDeferredModels = false
        deferredWarmTask?.cancel()
        deferredWarmTask = nil

        isExpandingFromSplash = false
        completedShortcuts = []
        nudgeMessage = nil
        stage = initialStage
        tourBeat = beat
        if initialStage == .splash {
            // Keep 100% of CPU and MainActor free for Splash intro + real window prep at t = 0;
            // `.arrival` fires from `SplashBezelBounceStage` at `t = 0` once `isSplashAudioReady` is true.
            splashReplayNonce += 1
            if !splashPreviewStartedForCurrentLaunch {
                startSplashLivePreviewCapture()
            }
            splashPreviewStartedForCurrentLaunch = false
        } else {
            splashPreviewStartedForCurrentLaunch = false
            ensureDeferredModelsStarted()
            if initialStage == .tour {
                runCurrentTourBeat()
            } else if initialStage == .importData {
                if model.importer.phase == .idle {
                    model.importer.detect()
                }
            }
        }

        onStageChange?(stage, tourBeat)
    }

    private func ensureDeferredModelsStarted() {
        guard !didStartDeferredModels else { return }
        didStartDeferredModels = true
        model.agents.start()
        model.makeItYours.start()
        model.computerUse.start()
        if model.importer.phase == .idle {
            model.importer.detect()
        }
        probeClassicImportIfNeeded()
        lastKnownAccessibility = model.computerUse.permissions.accessibility
        lastKnownScreenRecording = model.computerUse.permissions.screenRecording
        startPermissionWatcher()
        loadAgentIcons()
        loadBackdropThumbnails()
        refreshClaudeCLISignIn()
    }

    public func stop(preserveAudioRingOut: Bool = false) {
        tourTask?.cancel()
        tourTask = nil
        splashPreviewTask?.cancel()
        splashPreviewTask = nil
        deferredWarmTask?.cancel()
        deferredWarmTask = nil
        expansionTask?.cancel()
        expansionTask = nil
        nudgeClearTask?.cancel()
        nudgeClearTask = nil
        permissionWatchTask?.cancel()
        permissionWatchTask = nil
        classicProbeTask?.cancel()
        classicProbeTask = nil
        classicImportTask?.cancel()
        classicImportTask = nil
        didStartDeferredModels = false
        splashPreviewStartedForCurrentLaunch = false
        model.agents.stop()
        model.importer.stopDetecting()
        model.makeItYours.stop()
        model.computerUse.stop()
        if preserveAudioRingOut {
            sound.finishAndStopAfterRingOut(delay: 5.4, fadeDuration: 0.8)
        } else {
            sound.stop()
        }
    }

    public func toggleMute() {
        sound.toggleMute()
        isMuted = sound.isMuted
    }

    public func setMuted(_ muted: Bool) {
        sound.setMuted(muted)
        isMuted = sound.isMuted
    }

    public func toggleLaunchAtLogin() {
        let next = !launchAtLogin
        do {
            if next {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Unsigned dev builds may refuse SMAppService registration; still reflect UI toggle.
        }
        launchAtLogin = next
        sound.play(.interact)
    }

    public func notifySplashIntroMounted() {
        onSplashIntroMounted?()
    }

    public func setSplashWindowAlpha(_ alpha: Double, durationMs: Double) {
        guard stage == .splash, !isExpandingFromSplash else { return }
        onSplashWindowAlpha?(alpha, durationMs)
    }

    public func setSplashSidebarVisible(_ visible: Bool, animated: Bool) {
        guard stage == .splash, !isExpandingFromSplash else { return }
        if animated {
            onSplashSidebarAnimateSync?()
        }
        host?.splashSetSidebarVisible(visible, animated: animated)
    }

    public func scrubSplashTransition(
        active: Bool,
        appVisible: Bool,
        scaleProgress: Double,
        blankAlpha: Double,
        hudAlpha: Double,
        beat1Phase: Int
    ) {
        guard stage == .splash, !isExpandingFromSplash else { return }
        onScrubSplashTransition?(active, appVisible, scaleProgress, blankAlpha, hudAlpha, beat1Phase)
    }

    /// Real-window Splash -> Beat 1 sequence triggered by "Get Started":
    /// 1. The REAL live `cmux` `NSWindow` (already staged on the 3-pane `dashboard` workspace and
    ///    optically scaled to `splashRect`) zooms smoothly at 120fps from `splashRect` -> `showcaseAppRect`
    ///    (`1.00x` identity) simultaneously while Splash chrome fades out and Beat 1 HUD fades in.
    /// 2. Once at `1.00x`, flashes `⌘ N | New Workspace` on screen, opens a real fresh `webapp`
    ///    workspace with cmux's real centered `New Tab` composer, types the prompt live with synced
    ///    keystroke SFX, submits it into Agent Chat, and runs Beat 1 through completion.
    public func beginTourFromSplash() {
        guard stage == .splash, !isExpandingFromSplash else { return }
        splashPreviewTask?.cancel()
        splashPreviewTask = nil
        isExpandingFromSplash = true
        sound.play(.stepForward)
        // Simultaneously optically zooms the REAL cmux `NSWindow` from `splashRect` -> `showcaseAppRect`
        // at 120fps while Splash chrome dissolves cleanly out; `completeSplashExpansion()` is invoked
        // directly from the `CADisplayLink` completion tick for a zero-gap landing into Beat 1.
        onBeginSplashExpansion?()

        // Safety fallback only if no scaler completion fires (e.g., headless unit tests without a window).
        expansionTask?.cancel()
        expansionTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: 700)
            guard let self, !Task.isCancelled, self.stage == .splash, self.isExpandingFromSplash else { return }
            self.completeSplashExpansion()
        }
    }

    /// Invoked directly on the final `CADisplayLink` tick of `RealWindowOpticalScaler.animate` so
    /// the `.tour` stage handoff occurs on the exact landing frame with zero post-scale pause.
    public func completeSplashExpansion() {
        guard stage == .splash, isExpandingFromSplash else { return }
        expansionTask?.cancel()
        isExpandingFromSplash = false
        stage = .tour
        tourBeat = .chat
        tourBeatInteractiveComplete = false
        tourStatusHint = nil
        nudgeMessage = nil
        sound.play(.tourBeat1)
        onStageChange?(.tour, .chat)

        expansionTask = Task { [weak self] in
            guard let self else { return }
            // Brief 320ms hold on the full-size 1.00x real 3-pane `cmux` window before `⌘ N | New Workspace`.
            await OnboardingClock.pause(milliseconds: 320)
            guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }

            self.tourTask?.cancel()
            self.tourTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }
                await self.host?.runRealNewWorkspaceAndBeat1(
                    onCommandN: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .chat else { return }
                        self.sound.play(.interact)
                        self.onShortcutHUDFlash?("⌘ N", "New Workspace", 920)
                    },
                    onKeystroke: { [weak self] in
                        self?.sound.play(.keystroke)
                    },
                    onReturn: { [weak self] in
                        self?.sound.play(.keyReturn)
                    },
                    onCompleted: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .chat else { return }
                        self.tourBeatInteractiveComplete = true
                        self.sound.play(.notification)
                        self.onSpotlightRefresh?()
                    }
                )
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat, self.tourBeatInteractiveComplete else { return }
                await OnboardingClock.pause(milliseconds: 40)
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }
                self.setTourBeat(.shortcuts, playEntrySound: false)
            }
        }
    }

    /// Pre-stages and paints all real cmux panes (3-pane `webapp` showcase, pre-warmed `New Tab`
    /// composers, and the `splash-intro` Ghostty terminal with sidebar collapsed) while the real
    /// window is ordered in at `alpha = 0` so Splash reveals the live window with zero swap.
    public func refreshSplashSidebarMetrics() {
        if let metrics = host?.splashSidebarMetrics() {
            if metrics.dividerX > 40 {
                splashSidebarWidth = CGFloat(metrics.dividerX)
            }
            if splashSidebarMetrics != metrics {
                splashSidebarMetrics = metrics
            }
        } else if let w = host?.sidebarWidth(), w > 40 {
            splashSidebarWidth = w
        }
    }

    private func startSplashLivePreviewCapture() {
        isSplashRealWindowReady = false
        splashBackdropAuroraProgress = 0
        splashPreviewTask?.cancel()
        splashPreviewTask = Task { [weak self] in
            guard let self else { return }
            await self.host?.prepareSplashLivePreview()
            guard !Task.isCancelled else { return }
            self.refreshSplashSidebarMetrics()
            self.isSplashRealWindowReady = true
            self.onSplashPreviewReady?()
            // Pre-warm all post-Splash models in RAM right after the crossfade settles so
            // Stages 3-6 open in <20ms without ever competing with Splash startup.
            self.deferredWarmTask?.cancel()
            self.deferredWarmTask = Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 350)
                guard let self, !Task.isCancelled else { return }
                self.ensureDeferredModelsStarted()
            }
        }
    }

    public func goTo(stage target: ImmersiveStage, beat: TourBeat? = nil, playSound: Bool = true) {
        guard classicImport.phase != .importing else { return }
        if target != .splash {
            ensureDeferredModelsStarted()
        }
        let movingForward = target.rawValue >= stage.rawValue
        let wasTour = (stage == .tour)
        expansionTask?.cancel()
        expansionTask = nil
        tourTask?.cancel()
        tourTask = nil
        isExpandingFromSplash = false
        tourStatusHint = nil
        nudgeMessage = nil
        tourBeatInteractiveComplete = false

        stage = target
        if let beat {
            tourBeat = beat
        } else if target == .tour {
            tourBeat = .chat
        }

        if playSound {
            if target != .splash && target != .tour {
                sound.play(movingForward ? .stepForward : .stepBack)
            }
        }

        if wasTour && target != .tour {
            host?.stopTourDemos()
            if target != .personalize {
                Task { [weak self] in
                    await self?.host?.cleanupTourWorkspaces()
                }
            }
        }

        if target == .agents {
            host?.setPersonalizeBackgroundComposerHidden(false)
            model.agents.refresh(recheck: true)
            loadAgentIcons()
            refreshClaudeCLISignIn()
        } else if target == .importData {
            host?.setPersonalizeBackgroundComposerHidden(false)
            if model.importer.phase == .idle {
                model.importer.detect()
            }
            probeClassicImportIfNeeded()
        } else if target == .personalize {
            host?.previewWorkStyle(model.makeItYours.choices.workStyle)
            host?.setPersonalizeBackgroundComposerHidden(true)
        } else if target == .tour {
            host?.setPersonalizeBackgroundComposerHidden(false)
            runCurrentTourBeat()
        } else {
            host?.setPersonalizeBackgroundComposerHidden(false)
        }

        if target == .splash {
            splashReplayNonce += 1
            startSplashLivePreviewCapture()
        } else {
            splashPreviewTask?.cancel()
            splashPreviewTask = nil
        }

        onStageChange?(stage, tourBeat)
    }

    /// Advances to the next beat/stage. When `respectGate` is true and the current beat has an
    /// incomplete required action, fires a tactile shake + flash nudge instead of advancing.
    public func advance(respectGate: Bool = true) {
        if stage == .splash {
            beginTourFromSplash()
            return
        }
        if stage == .tour {
            if respectGate, isCurrentBeatGated {
                triggerGatedNudge()
                return
            }
            if let nextBeat = TourBeat(rawValue: tourBeat.rawValue + 1) {
                setTourBeat(nextBeat)
            } else {
                goTo(stage: .agents)
            }
            return
        }
        if stage == .importData {
            if classicImport.phase == .importing {
                return
            }
            let importer = model.importer
            if importer.justStarted || importer.phase == .detecting {
                return
            }
            if importer.explainingAccess != nil {
                sound.play(.interact)
                importer.continueAccess()
                return
            }
            if importer.isConfirmingPasswords {
                if importer.canStart {
                    sound.play(.interact)
                    importer.start()
                }
                return
            }
            if importer.canStart {
                sound.play(.interact)
                importer.start()
                return
            }
        }
        if let next = ImmersiveStage(rawValue: stage.rawValue + 1) {
            goTo(stage: next)
        } else {
            finish(completed: true)
        }
    }

    /// True when the current Tour beat's primary `Continue` / `Next` button is visible and ready
    /// to advance (so clicking elsewhere on the screen can give the button a subtle attention hop).
    public var isReadyToContinueTour: Bool {
        guard stage == .tour, !isCurrentBeatGated else { return false }
        switch tourBeat {
        case .chat:
            return false
        case .shortcuts:
            return true
        case .browser, .jumpBack:
            return tourBeatInteractiveComplete
        }
    }

    public func triggerGatedNudge() {
        // On Beat 4 (notification step), shake the ring/square around the `checkout-api`
        // notification row instead of showing the bottom nudge banner.
        if stage == .tour, tourBeat == .jumpBack, !tourBeatInteractiveComplete {
            sound.play(.nudge)
            onNotificationRingShake?()
            return
        }
        nudgeToken += 1
        nudgeMessage = missingRequirementHint ?? "Complete this step first"
        sound.play(.nudge)
        onSpotlightRefresh?()
        nudgeClearTask?.cancel()
        nudgeClearTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: 2200)
            guard let self, !Task.isCancelled else { return }
            self.nudgeMessage = nil
            self.onSpotlightRefresh?()
        }
    }

    public func triggerContinueNudge() {
        nudgeToken += 1
        sound.play(.hover)
    }

    public func goBack() {
        if stage == .importData {
            if classicImport.phase == .importing {
                return
            }
            let importer = model.importer
            if importer.explainingAccess != nil {
                if !importer.requestingAccess {
                    sound.play(.stepBack)
                    importer.cancelAccess()
                }
                return
            }
            if importer.isConfirmingPasswords {
                if !importer.authorizing {
                    sound.play(.stepBack)
                    importer.backFromConsent()
                }
                return
            }
        }
        if stage == .tour {
            if let prevBeat = TourBeat(rawValue: tourBeat.rawValue - 1) {
                setTourBeat(prevBeat)
                return
            }
        }
        if let prev = ImmersiveStage(rawValue: stage.rawValue - 1) {
            goTo(stage: prev)
        }
    }

    public func setTourBeat(_ beat: TourBeat, playEntrySound: Bool = true) {
        expansionTask?.cancel()
        expansionTask = nil
        tourTask?.cancel()
        tourTask = nil
        isExpandingFromSplash = false
        tourBeatInteractiveComplete = false
        tourStatusHint = nil
        nudgeMessage = nil
        if beat == .shortcuts {
            completedShortcuts = []
        }
        tourBeat = beat
        if stage != .tour {
            stage = .tour
        }
        splashPreviewTask?.cancel()
        splashPreviewTask = nil
        onStageChange?(stage, tourBeat)
        runCurrentTourBeat(playEntrySound: playEntrySound)
    }

    public func replayCurrentBeat() {
        if stage == .tour {
            setTourBeat(tourBeat)
        } else {
            goTo(stage: stage, playSound: true)
        }
    }

    public func resetDemoState() {
        splashPreviewTask?.cancel()
        splashPreviewTask = nil
        expansionTask?.cancel()
        expansionTask = nil
        tourTask?.cancel()
        tourTask = nil
        isExpandingFromSplash = false
        completedShortcuts = []
        tourBeatInteractiveComplete = false
        tourStatusHint = nil
        nudgeMessage = nil
        sound.play(.stepBack)
        Task { [weak self] in
            guard let self else { return }
            await self.host?.cleanupTourWorkspaces()
            self.goTo(stage: .splash, beat: .chat, playSound: false)
        }
    }

    public func markShortcutPracticed(_ actionID: String) {
        let inserted = completedShortcuts.insert(actionID).inserted
        nudgeMessage = nil
        if inserted {
            sound.play(.granted)
            switch actionID {
            case "splitRight":
                onShortcutHUDFlash?("⌘ D", "Split Right", 560)
            case "openBrowser":
                onShortcutHUDFlash?("⇧ ⌘ L", "Open Browser", 560)
            case "splitDown":
                onShortcutHUDFlash?("⇧ ⌘ D", "Split Down", 560)
            case "newSurface":
                onShortcutHUDFlash?("⌃ `", "Open Terminal", 560)
            default:
                break
            }
        } else {
            sound.play(.interact)
        }
        if completedShortcuts.count >= Self.shortcutOrder.count {
            tourBeatInteractiveComplete = true
            tourStatusHint = "Workspace built — Chat, Browser & Terminal ready."
        } else if let next = missingRequirementHint {
            tourStatusHint = next
        }
        onSpotlightRefresh?()
    }

    public func triggerTourShortcut(_ actionID: String) {
        guard stage == .tour, tourBeat == .shortcuts else { return }
        // Once all 5 steps are complete, ignore repeat shortcut presses so the workspace layout stays intact.
        guard let required = nextRequiredShortcutID else { return }
        // Enforce exact single-step progression (⌘D -> ⇧⌘L -> URL -> ⇧⌘D -> ⌃`):
        // reject BOTH out-of-order shortcuts AND accidental repeats of already-completed steps.
        guard required == actionID else {
            triggerGatedNudge()
            return
        }
        // Mark BEFORE performing so rapid double-taps or key repeats can never fire twice.
        markShortcutPracticed(actionID)
        host?.performTourShortcut(actionID)
    }

    public func simulatePermissionGrant() {
        if !effectiveAccessibilityGranted {
            simulatedAccessibilityGranted = true
            sound.play(.granted)
        } else if !effectiveScreenRecordingGranted {
            simulatedScreenRecordingGranted = true
            sound.play(.granted)
        } else {
            simulatedAccessibilityGranted = false
            simulatedScreenRecordingGranted = false
            sound.play(.stepBack)
        }
    }

    public func finish(completed: Bool) {
        guard classicImport.phase != .importing else { return }
        splashPreviewTask?.cancel()
        splashPreviewTask = nil
        expansionTask?.cancel()
        expansionTask = nil
        tourTask?.cancel()
        tourTask = nil
        if completed {
            sound.play(.finale)
        }
        onRequestClose?(completed)
    }

    private func runCurrentTourBeat(playEntrySound: Bool = true) {
        let beat = tourBeat
        tourTask?.cancel()
        tourTask = Task { [weak self] in
            guard let self else { return }
            await self.model.makeItYours.source?.settled()
            guard !Task.isCancelled else { return }
            switch beat {
            case .chat:
                if playEntrySound {
                    sound.play(.tourBeat1)
                }
                await host?.runTourBeat1 { [weak self] in
                    guard let self, self.stage == .tour, self.tourBeat == .chat else { return }
                    self.tourBeatInteractiveComplete = true
                    self.sound.play(.notification)
                    self.onSpotlightRefresh?()
                }
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat, self.tourBeatInteractiveComplete else { return }
                await OnboardingClock.pause(milliseconds: 40)
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }
                self.setTourBeat(.shortcuts, playEntrySound: false)

            case .shortcuts:
                if playEntrySound {
                    sound.play(.tourBeat2)
                }
                await host?.runTourBeat2 { [weak self] stepID in
                    guard let self, self.stage == .tour, self.tourBeat == .shortcuts else { return }
                    guard !self.completedShortcuts.contains(stepID) else { return }
                    self.markShortcutPracticed(stepID)
                }

            case .browser:
                await host?.runTourBeat3(
                    onKeystroke: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .browser else { return }
                        self.sound.play(.keystroke)
                    },
                    onReturn: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .browser else { return }
                        self.sound.play(.keyReturn)
                    },
                    onClick: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .browser else { return }
                        self.sound.play(.mouseClick)
                    },
                    runCalculatorDemo: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .browser else { return false }
                        return await self.onRunCalculatorDemo?() ?? false
                    },
                    onCompleted: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .browser else { return }
                        self.tourBeatInteractiveComplete = true
                        self.sound.play(.notification)
                    }
                )

            case .jumpBack:
                sound.play(.tourBeat4)
                await host?.runTourBeat4 { [weak self] in
                    guard let self, self.stage == .tour, self.tourBeat == .jumpBack else { return }
                    if !self.tourBeatInteractiveComplete {
                        self.tourBeatInteractiveComplete = true
                        self.nudgeMessage = nil
                        self.tourStatusHint = "Switched to checkout-api."
                        self.sound.play(.granted)
                        self.onSpotlightRefresh?()
                    }
                }
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .jumpBack else { return }
                self.onSpotlightRefresh?()
                sound.play(.notification)
            }
        }
    }

    private func startPermissionWatcher() {
        permissionWatchTask?.cancel()
        permissionWatchTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let acc = self.model.computerUse.permissions.accessibility
                let scr = self.model.computerUse.permissions.screenRecording
                if (acc && !self.lastKnownAccessibility) || (scr && !self.lastKnownScreenRecording) {
                    self.sound.play(.granted)
                }
                self.lastKnownAccessibility = acc
                self.lastKnownScreenRecording = scr
                await OnboardingClock.pause(milliseconds: 400)
            }
        }
    }

    public func loadAgentIcons() {
        guard let host else { return }
        for agent in model.agents.agents + model.agents.installable {
            if agentIcons[agent.id] == nil, let icon = host.agentIcon(agent, side: 24) {
                agentIcons[agent.id] = icon
            }
        }
    }

    /// Metadata-only check for cmux Classic workspaces or settings to offer on Stage 4 (`Import`).
    public func probeClassicImportIfNeeded() {
        switch classicImport.phase {
        case .importing, .done, .classicRunning, .failed:
            return
        case .idle:
            classicImport.phase = .checking
        case .checking, .unavailable, .available, .alreadyImported:
            break
        }
        classicProbeTask?.cancel()
        classicProbeTask = Task { [weak self] in
            guard let self, let host = self.host else {
                self?.classicImport.phase = .unavailable
                return
            }
            let availability = await host.probeClassicImport()
            guard !Task.isCancelled else { return }
            guard self.classicImport.phase != .importing, self.classicImport.phase != .done else { return }
            switch availability {
            case .unavailable:
                self.classicImport.phase = .unavailable
            case .available:
                self.classicImport.phase = .available
            case .alreadyImported:
                self.classicImport.phase = .alreadyImported
            }
        }
    }

    /// Starts the consented cmux Classic import from Stage 4 (`Import`), tracking progress and result.
    public func startClassicImport() {
        switch classicImport.phase {
        case .importing, .done, .alreadyImported:
            return
        case .idle, .checking, .unavailable, .available, .classicRunning, .failed:
            break
        }
        classicProbeTask?.cancel()
        classicProbeTask = nil
        classicImport = ImmersiveClassicImportState(phase: .importing, progress: 0)
        sound.play(.interact)
        classicImportTask?.cancel()
        classicImportTask = Task { [weak self] in
            guard let self, let host = self.host else {
                self?.classicImport = ImmersiveClassicImportState(phase: .unavailable)
                return
            }
            let result = await host.runClassicImport { [weak self] fraction in
                guard let self, self.classicImport.phase == .importing else { return }
                self.classicImport.progress = max(0, min(1, fraction))
            }
            guard !Task.isCancelled else { return }
            switch result {
            case .imported(let workspaces, let settingsOnly, let notice):
                self.classicImport = ImmersiveClassicImportState(
                    phase: .done,
                    progress: 1,
                    workspaces: workspaces,
                    settingsOnly: settingsOnly,
                    message: notice
                )
                self.sound.play(.granted)
            case .alreadyHere:
                self.classicImport = ImmersiveClassicImportState(phase: .alreadyImported, progress: 1)
                self.sound.play(.granted)
            case .classicRunning(let notice):
                self.classicImport = ImmersiveClassicImportState(phase: .classicRunning, progress: 0, message: notice)
                self.sound.play(.nudge)
            case .nothingSaved:
                self.classicImport = ImmersiveClassicImportState(phase: .unavailable, progress: 0)
            case .failed(let reason):
                self.classicImport = ImmersiveClassicImportState(phase: .failed, progress: 0, message: reason)
                self.sound.play(.nudge)
            }
        }
    }

    public func refreshClaudeCLISignIn() {
        Task { [weak self] in
            let signedIn = await Task.detached(priority: .utility) { () -> Bool in
                let path = URL.homeDirectory.appendingPathComponent(".claude.json")
                guard let data = try? Data(blockingContentsOf: path),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return false
                }
                if let acct = obj["oauthAccount"] as? [String: Any], !acct.isEmpty {
                    return true
                }
                return false
            }.value
            self?.claudeCLISignedIn = signedIn
        }
    }

    private func loadBackdropThumbnails() {
        let curatedIDs = [
            "dahl-dresden-moonlight",
            "roerich-himalayas",
            "van-gogh-starry-night",
            "friedrich-forest-moonlight",
            "el-greco-view-of-toledo",
        ]
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> [(String, CGImage)] in
                var decoded: [(String, CGImage)] = []
                for id in curatedIDs {
                    if let art = BackdropArt(id: id),
                       let url = art.thumbnailURL,
                       let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                       let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                        decoded.append((id, cg))
                    }
                }
                return decoded
            }.value
            guard let self else { return }
            for (id, cg) in result {
                self.backdropThumbnails[id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}
