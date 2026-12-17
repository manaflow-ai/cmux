public import AppKit
import CmuxNextBrowserImport
import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextSettings
public import Foundation
import ImageIO
public import Observation

/// Host seam that lets `CmuxNextOnboarding` orchestrate the REAL cmux app window
/// without introducing a circular dependency from `CmuxNextOnboarding` to `CmuxNextApp`.
@MainActor
public protocol ImmersiveOnboardingHost: AnyObject, ImmersiveClassicImportCapable {
    /// Returns the real cmux `NSWindow` to feature on center stage.
    func realAppWindow() -> NSWindow?
    /// Ensures a live cmux window exists if `realAppWindow()` is ever missing during onboarding.
    func recoverFeaturedWindow() async -> NSWindow?
    /// True when onboarding runs in its own fresh temporary window instead of the user's window.
    var ownsDedicatedOnboardingWindow: Bool { get }
    var onDedicatedWindowReady: (@MainActor () -> Void)? { get set }
    var onNewMessageSpotlight: (@MainActor (NewMessageSpotlightCircle?) -> Void)? { get set }
    /// Restores focus to the user's untouched window after closing a dedicated onboarding window.
    func restoreUserWindowAfterDedicatedExit()
    /// Ensures the preview window + real user settings are ready before showing `Make cmux yours`.
    func preparePersonalizeStage() async
    /// Cleans up Tour demo workspaces; `keepingDedicatedWindow` keeps a clean preview workspace when
    /// staying inside onboarding (e.g. moving from Tour to Agents/Make cmux yours).
    func cleanupTourWorkspaces(keepingDedicatedWindow: Bool) async
    /// Current width in points of the real cmux sidebar so the spotlight mask aligns 1:1 with the divider.
    func sidebarWidth() -> CGFloat
    func splashSidebarMetrics() -> SplashSidebarMetrics?
    /// Exact rect of the Beat 4 target workspace row (`checkout-api`) in the real app window's
    /// bottom-left AppKit coordinates, queried live from `SidebarRowAnchor`.
    func beat4TargetRowRectInWindow() -> NSRect?
    /// Sweeps any leftover demo workspaces and prepares Beat 1 (`webapp` clean chat replay).
    /// Invokes `onCompleted` once every character and animation in Beat 1 has finished rendering.
    func runTourBeat1(onCompleted: (@MainActor () -> Void)?) async
    /// Stays on `webapp` for Beat 2 (`⌘D` -> `⌘L` -> any website -> `⇧⌘D` -> `⌃` terminal) and reports real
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
    /// Runs a real cmux shortcut action (`splitRight`, `focusLocation`, `splitDown`, `newSurface`) in the real window.
    func performTourShortcut(_ actionID: String)
    /// Returns the live `OnboardingModel` wired to real `AppOnboardingServices` and `FirstRunChoicesSource`.
    func makeOnboardingModel() -> OnboardingModel
    /// Optional agent icon renderer from `AgentSignInSource`.
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage?
    /// Called once when the immersive onboarding closes.
    func onboardingDidFinish(completed: Bool)
    /// Promotes any visible blank New Tab to show the one-time post-onboarding agent setup rows.
    func notifyPostOnboardingAgentsReady()
    /// Enables or disables native cmux onboarding action lock on `ActionRegistry` so menus, toolbars,
    /// sidebar buttons (Search, Settings, Account, `+`), palette, and destructive or out-of-step
    /// shortcuts cannot fire during onboarding.
    func setOnboardingActionLock(active: Bool, allowedActionIDs: Set<String>, onBlockedAction: (@MainActor () -> Void)?)
    /// Pre-stages and paints all real panes (`webapp` 3-pane showcase and pre-warmed `New Tab`
    /// composers with sidebar collapsed) while the real window is at `alpha = 0` so Splash opens
    /// with zero dead time and zero workspace cut.
    func prepareSplashLivePreview() async
    /// Starts post-Splash Tour/Beat 1 background workspace warmup once Splash has settled.
    func startPostSplashBackgroundWarmup()
    /// Opens or closes cmux's real sidebar natively (using cmux's own sidebar animation when `animated`).
    func splashSetSidebarVisible(_ visible: Bool, animated: Bool)
    /// Starts Beat 1's deterministic local Agent Chat replay immediately at t = 0 ms when the user
    /// clicks Get Started, so live thinking is already moving the moment the zoom lands.
    func startTourBeat1ReplayNow()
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
}

public extension ImmersiveOnboardingHost {
    func splashSidebarMetrics() -> SplashSidebarMetrics? { nil }
    func recoverFeaturedWindow() async -> NSWindow? { realAppWindow() }
    var ownsDedicatedOnboardingWindow: Bool { false }
    var onDedicatedWindowReady: (@MainActor () -> Void)? { get { nil } set {} }
    func restoreUserWindowAfterDedicatedExit() {}
    func preparePersonalizeStage() async {}
    func cleanupTourWorkspaces(keepingDedicatedWindow: Bool) async { await cleanupTourWorkspaces() }
    func startPostSplashBackgroundWarmup() {}
    func splashSetSidebarVisible(_ visible: Bool, animated: Bool) {}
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
    func notifyPostOnboardingAgentsReady() {}
}

/// Onboarding stages. Base cases preserve raw values 0...6; the feature-flagged stages sit at 7...8
/// and are spliced into `ImmersiveOnboardingState.activeStages` in their presentation order.
public enum ImmersiveStage: Int, CaseIterable, Sendable, Identifiable {
    case splash = 0
    case tour = 1
    case agents = 2
    case permissions = 3
    case importData = 4
    case personalize = 5
    case welcomeCard = 6
    case mobileQR = 7
    case pricingWall = 8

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
        case .mobileQR: "iPhone"
        case .pricingWall: "Plans"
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
        case .shortcuts: "Press ⌘D to split right, ⌘L for search, ⇧⌘D to split down, then ⌃` for a terminal."
        case .browser: "Mention @browser-use for the built-in browser and @computer-use to drive any native Mac app."
        case .jumpBack: "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply."
        }
    }
}

/// Observable state machine driving all onboarding stages, real models, gated interactive steps, audio cues,
/// and the quick-iteration Dev HUD.
@MainActor
@Observable
public final class ImmersiveOnboardingState {
    public var stage: ImmersiveStage = .splash
    public var featureFlags = OnboardingFeatureFlags()
    public var isSignedInToCmux = false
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
    /// Onboarding-only language selection (`"system"` or a shipped locale code). Never mutates the app's own `app.language` setting.
    public var onboardingLanguage: String = AppLanguageSetting.systemValue
    public var simulatedAccessibilityGranted = false
    public var simulatedScreenRecordingGranted = false
    public var launchAtLogin = false
    /// The person's own toggle wins over the status read that started at init.
    @ObservationIgnored private var didToggleLaunchAtLogin = false
    /// Non-blocking check for Claude Code CLI's local `~/.claude.json` `oauthAccount` entry
    /// (since `acpmux` reports Keychain-backed Claude auth as `.unknown` until a session runs).
    public var claudeCLISignedIn = false
    /// True while the Agents stage has an inline OAuth / device-code sign-in card open so keyboard
    /// shortcuts (`m`, `r`, digits, arrows, Return) never hijack typing or pasting a code.
    public var isAgentsInlineSignInActive = false
    public var backdropThumbnails: [String: NSImage] = [:]
    public var agentIcons: [String: NSImage] = [:]
    public var appIcon: NSImage
    public var computerUseIcon: NSImage?
    public var splashReplayNonce: Int = 0
    public private(set) var isSplashGetStartedVisible = false
    public var tourStatusHint: String?
    public var classicImport: ImmersiveClassicImportState { get { classicImportRunner.state } set { classicImportRunner.state = newValue } }

    /// Sequential shortcuts completed during Beat 2 (`splitRight`, `focusLocation`, `visitWebsite`, `splitDown`, `newSurface`).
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
    let importImages = OnboardingPageImages()
    @ObservationIgnored public weak var host: (any ImmersiveOnboardingHost)?
    @ObservationIgnored public var onStageChange: ((ImmersiveStage, TourBeat) -> Void)?
    @ObservationIgnored public var onSpotlightRefresh: (() -> Void)?
    @ObservationIgnored public var onNotificationRingShake: (() -> Void)?
    @ObservationIgnored public var onShortcutHUDFlash: ((String, String, Int) -> Void)?
    @ObservationIgnored public var onSplashPreviewReady: (() -> Void)?
    @ObservationIgnored public var onSplashWindowAlpha: ((Double, Double) -> Void)?
    /// The Splash intro's timeline, which the page and the app share (``SplashIntroTimeline``).
    @ObservationIgnored let splashIntro = SplashIntroTimeline()
    @ObservationIgnored public var onSplashTypingFinished: (() -> Void)?
    @ObservationIgnored public var onSplashSettled: (() -> Void)?
    @ObservationIgnored public var onSplashSidebarAnimateSync: (() -> Void)?
    @ObservationIgnored public var onBeginSplashExpansion: (() -> Void)?
    @ObservationIgnored public var onClickSidebarNewWorkspace: ((@MainActor () -> Void) async -> Void)?
    @ObservationIgnored public var onRunCalculatorDemo: (() async -> Bool)?
    @ObservationIgnored public var onRequestClose: ((Bool) -> Void)?
    @ObservationIgnored public var onRefreshFeatureFlags: (@MainActor () -> Void)?
    @ObservationIgnored public var onRecordFeatureFlagExposure: (@MainActor (ImmersiveStage) -> Void)?
    @ObservationIgnored public var onOpenBilling: (@MainActor (String?) -> Void)?
    @ObservationIgnored public var onSignInToCmux: (@MainActor () -> Void)?
    @ObservationIgnored public var onTrackAnalyticsEvent: (@MainActor (String, [String: String]) -> Void)?
    @ObservationIgnored public var onOpenLanguageMenu: (@MainActor (String, CGRect) -> Void)?
    @ObservationIgnored public var onOnboardingLanguageChange: (@MainActor (String) -> Void)?

    @ObservationIgnored private var tourTask: Task<Void, Never>?
    @ObservationIgnored private var splashPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var expansionTask: Task<Void, Never>?
    @ObservationIgnored private var stagePrepTask: Task<Void, Never>?
    @ObservationIgnored private var nudgeClearTask: Task<Void, Never>?
    @ObservationIgnored private var permissionWatchTask: Task<Void, Never>?
    @ObservationIgnored private var deferredWarmTask: Task<Void, Never>?
    @ObservationIgnored private let classicImportRunner = ImmersiveClassicImportRunner()
    @ObservationIgnored private var didStartDeferredModels = false
    @ObservationIgnored private var splashPreviewStartedForCurrentLaunch = false
    @ObservationIgnored private var lastKnownAccessibility = false
    @ObservationIgnored private var lastKnownScreenRecording = false
    @ObservationIgnored private var hasPrimedPermissionWatcher = false

    public static let shortcutOrder: [(id: String, keys: String, label: String)] = [
        ("splitRight", "⌘D", "Split Right"),
        ("focusLocation", "⌘L", "Focus Search"),
        ("visitWebsite", "URL ↵", "Type any URL"),
        ("splitDown", "⇧⌘D", "Split Down"),
        ("newSurface", "⌃`", "Open Terminal"),
    ]

    public init(model: OnboardingModel, host: (any ImmersiveOnboardingHost)?) {
        self.model = model
        self.host = host
        self.appIcon = NSApp?.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
        self.computerUseIcon = ComputerUseAppIcon.tile
        self.isSplashAudioReady = sound.isReadyForSplash
        let images = importImages
        model.importer.browserFilter = { browser, appURL in
            browser.listsForBookmarks && !browser.isFoundOnDisk
                && images.installedBrowserURL(browser, appURL: appURL) != nil
        }
        sound.onSplashReadyChange = { [weak self] ready in
            guard let self, self.isSplashAudioReady != ready else { return }
            self.isSplashAudioReady = ready
        }
        LaunchAtLoginItem.readOffMain { [weak self] enabled in if let self, !self.didToggleLaunchAtLogin { self.launchAtLogin = enabled } }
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

    /// The agents the Agents stage lists as installed (the source already leaves out Chief and second
    /// profiles, ``OnboardingAgent/listsAsAgent(_:among:)``).
    public var detectedAgentCount: Int { model.agents.agents.count }

    /// True when `agent` is known signed in via acpmux health/confirmation, provider readiness
    /// (`_acpmux/account/readiness`), or Claude Code's local `~/.claude.json` `oauthAccount`.
    public func isAgentSignedIn(_ agent: OnboardingAgent) -> Bool {
        if model.agents.countsAsSignedIn(agent) { return true }
        let id = agent.id.lowercased()
        if agent.installed,
           let signIn = model.agents.source?.onboardingSignIn?.state(),
           let providers = signIn.readiness["providers"]?.arrayValue,
           providers.contains(where: {
               $0["family"]?.stringValue?.lowercased() == id && $0["state"]?.stringValue == "ready"
           }) {
            return true
        }
        if id == "claude", agent.installed, claudeCLISignedIn { return true }
        return false
    }

    /// Connected account label (e.g. email) when `_acpmux/account/readiness` reports `ready`.
    public func agentAccountLabel(_ agent: OnboardingAgent) -> String? {
        let id = agent.id.lowercased()
        guard agent.installed,
              let signIn = model.agents.source?.onboardingSignIn?.state(),
              let providers = signIn.readiness["providers"]?.arrayValue,
              let provider = providers.first(where: {
                  $0["family"]?.stringValue?.lowercased() == id && $0["state"]?.stringValue == "ready"
              }) else { return nil }
        if let label = provider["label"]?.stringValue, !label.isEmpty { return label }
        if let accountID = provider["account"]?.stringValue,
           let accounts = signIn.accounts.arrayValue,
           let match = accounts.first(where: { $0["id"]?.stringValue == accountID }) {
            return match["email"]?.stringValue ?? match["name"]?.stringValue ?? accountID
        }
        return nil
    }

    /// Next uncompleted shortcut on Beat 2 (nil once all 5 are done).
    public var nextRequiredShortcutID: String? {
        guard stage == .tour, tourBeat == .shortcuts else { return nil }
        return Self.shortcutOrder.first { !completedShortcuts.contains($0.id) }?.id
    }

    /// Exact set of cmux `ActionID`s permitted by `ActionRegistry` right now.
    /// Scoped strictly to the single active Beat 2 sub-step so users cannot double-split
    /// (e.g. pressing ⇧⌘D again on Step 5) or trigger out-of-order shortcuts from menus or keys.
    public var isBeat4WorkspaceRevealed: Bool { tourBeat == .jumpBack && (tourBeatInteractiveComplete || tourStatusHint != nil) }
    public var allowedOnboardingActionIDs: Set<String> {
        guard stage == .tour else { return [] }
        if tourBeat == .jumpBack { return isBeat4WorkspaceRevealed ? [] : ["jumpToUnread"] }
        guard tourBeat == .shortcuts else { return [] }
        switch nextRequiredShortcutID {
        case "splitRight":
            return ["splitRight"]
        case "focusLocation":
            return ["focusLocation", "focusBrowserAddressBar"]
        case "visitWebsite":
            return ["focusLocation", "focusBrowserAddressBar", "focusAddressBar", "openBrowser", "newTab.submit", "browser.back", "browser.forward", "browser.reload"]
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
            case "focusLocation": return "Press ⌘L to focus search"
            case "visitWebsite": return "Type any URL in the address bar and press ↵"
            case "splitDown": return "Press ⇧⌘D to split down"
            case "newSurface": return "Press ⌃` to open a terminal"
            default: return "Complete \(next.label)"
            }
        case .jumpBack:
            return isBeat4WorkspaceRevealed ? nil : "Click checkout-api or press ⇧⌘U"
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

    public func start(at initialStage: ImmersiveStage = .splash, beat: TourBeat = .chat, deferSplashPreview: Bool = false) {
        sound.start()
        didStartDeferredModels = false
        deferredWarmTask?.cancel()
        deferredWarmTask = nil

        isExpandingFromSplash = false
        isSplashGetStartedVisible = false
        isAgentsInlineSignInActive = false
        completedShortcuts = []
        nudgeMessage = nil
        stage = initialStage
        tourBeat = beat
        if initialStage == .splash {
            // Keep 100% of CPU and MainActor free for Splash WKWebView boot at t = 0; when
            // `deferSplashPreview` is true, `prewarmSplashPreviewIfNeeded()` kicks off right after
            // `splashIntroMounted` so `overlayPage` mounts solo with zero contention.
            splashReplayNonce += 1
            if !deferSplashPreview {
                if !splashPreviewStartedForCurrentLaunch {
                    splashPreviewStartedForCurrentLaunch = true
                    startSplashLivePreviewCapture()
                }
            }
        } else {
            splashPreviewStartedForCurrentLaunch = false
            ensureDeferredModelsStarted()
            if initialStage == .tour {
                runCurrentTourBeat()
            } else if initialStage == .personalize {
                stagePrepTask?.cancel()
                stagePrepTask = Task { [weak self] in
                    guard let self else { return }
                    await self.host?.preparePersonalizeStage()
                    guard !Task.isCancelled, self.stage == .personalize else { return }
                    self.model.makeItYours.syncChoicesFromSource()
                    self.host?.previewWorkStyle(self.model.makeItYours.choices.workStyle)
                    self.host?.setPersonalizeBackgroundComposerHidden(true)
                    self.onStageChange?(.personalize, self.tourBeat)
                }
            } else if initialStage == .importData {
                if model.importer.phase == .idle {
                    model.importer.detect()
                }
            }
        }

        recordStageTransition(to: stage, isStart: true)
        onStageChange?(stage, tourBeat)
    }

    private func ensureDeferredModelsStarted() {
        guard !didStartDeferredModels else { return }
        didStartDeferredModels = true
        model.agents.start()
        model.makeItYours.start()
        model.computerUse.start()
        if model.importer.phase == .idle { model.importer.detect() }
        lastKnownAccessibility = model.computerUse.permissions.accessibility
        lastKnownScreenRecording = model.computerUse.permissions.screenRecording
        hasPrimedPermissionWatcher = false
        startPermissionWatcher()
        loadAgentIcons()
        loadBackdropThumbnails()
        refreshClaudeCLISignIn()
        // task-owner: one background warm of provider sign-ins after Splash settles; ends with the read.
        Task { [model] in await model.agents.source?.onboardingSignIn?.refresh() }
    }

    public func cancelInFlightWork() {
        tourTask?.cancel(); tourTask = nil
        splashPreviewTask?.cancel(); splashPreviewTask = nil
        deferredWarmTask?.cancel(); deferredWarmTask = nil
        expansionTask?.cancel(); expansionTask = nil
        stagePrepTask?.cancel(); stagePrepTask = nil
        nudgeClearTask?.cancel(); nudgeClearTask = nil
        permissionWatchTask?.cancel(); permissionWatchTask = nil
        classicImportRunner.cancel()
    }

    public func stop(preserveAudioRingOut: Bool = false) {
        cancelInFlightWork()
        didStartDeferredModels = false
        splashPreviewStartedForCurrentLaunch = false
        isAgentsInlineSignInActive = false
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

    public var appLanguageCode: String {
        onboardingLanguage
    }

    public var appLanguageChoices: [(id: String, name: String)] {
        if case .choice(let choices) = SettingsSchema.descriptor(for: AppLanguageSetting.configPath)?.kind {
            return choices.map { ($0.value, $0.title) }
        }
        return [
            (AppLanguageSetting.systemValue, "System"),
            ("en", "English"),
        ]
    }

    public var activeLanguageDisplayName: String {
        let choices = appLanguageChoices
        let code = appLanguageCode
        if code != AppLanguageSetting.systemValue,
           let direct = choices.first(where: { $0.id == code }) {
            return direct.name
        }
        let shipped = choices.filter { $0.id != AppLanguageSetting.systemValue }
        let preferred = Bundle.main.preferredLocalizations + Locale.preferredLanguages
        for raw in preferred {
            let tag = raw.replacingOccurrences(of: "_", with: "-")
            if let exact = shipped.first(where: { $0.id == tag }) { return exact.name }
            let parts = tag.split(separator: "-")
            let base = parts.first.map { String($0).lowercased() } ?? ""
            if base == "zh" {
                let traditional = parts.dropFirst().contains {
                    let s = $0.lowercased()
                    return s == "hant" || s == "tw" || s == "hk" || s == "mo"
                }
                let target = traditional ? "zh-Hant" : "zh-Hans"
                if let match = shipped.first(where: { $0.id == target }) { return match.name }
                continue
            }
            if base == "pt", let match = shipped.first(where: { $0.id == "pt-BR" }) { return match.name }
            if (base == "no" || base == "nn"), let match = shipped.first(where: { $0.id == "nb" }) { return match.name }
            if let match = shipped.first(where: { $0.id == base }) { return match.name }
        }
        return shipped.first(where: { $0.id == "en" })?.name ?? "English"
    }

    public func setAppLanguage(_ code: String) {
        let valid = AppLanguageSetting.values.contains(code) ? code : AppLanguageSetting.systemValue
        onboardingLanguage = valid
        onOnboardingLanguageChange?(valid)
        sound.play(.interact)
    }

    public func requestOpenLanguageMenu(surface: String, cssRect: CGRect) {
        sound.play(.interact)
        onOpenLanguageMenu?(surface, cssRect)
    }

    public func toggleLaunchAtLogin() {
        didToggleLaunchAtLogin = true
        launchAtLogin.toggle()
        LaunchAtLoginItem.set(launchAtLogin)
        sound.play(.interact)
    }

    public func notifySplashTypingFinished() { onSplashTypingFinished?() }
    public func notifySplashGetStartedVisible() { isSplashGetStartedVisible = true }
    public func notifySplashSettled() { isSplashGetStartedVisible = true; onSplashSettled?() }

    /// Warms post-Splash models and Beat 1 background workspaces once Splash finishes settling
    /// (zero CPU/MainActor contention during Splash cursor blinks, typing, and domino break).
    public func startPostSplashWarmupIfNeeded() {
        ensureDeferredModelsStarted()
        host?.startPostSplashBackgroundWarmup()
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
        sound.play(.tourBeat1)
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
        isSplashGetStartedVisible = false
        stage = .tour
        tourBeat = .chat
        tourBeatInteractiveComplete = false
        tourStatusHint = nil
        nudgeMessage = nil
        recordStageTransition(to: .tour, isStart: false); onStageChange?(.tour, .chat)

        expansionTask = Task { [weak self] in
            guard let self else { return }
            // Calm 480ms hold on the full-size 1.00x real 3-pane `cmux` window before clicking sidebar `+`.
            await OnboardingClock.pause(milliseconds: 480)
            guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }

            if let clickSidebarPlus = self.onClickSidebarNewWorkspace {
                await clickSidebarPlus { [weak self] in self?.sound.play(.mouseClick) }
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }
            }

            self.tourTask?.cancel()
            self.tourTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.stage == .tour, self.tourBeat == .chat else { return }
                await self.host?.runRealNewWorkspaceAndBeat1(
                    onCommandN: {},
                    onKeystroke: { [weak self] in self?.sound.play(.keystroke) },
                    onReturn: { [weak self] in self?.sound.play(.keyReturn) },
                    onCompleted: { [weak self] in
                        guard let self, self.stage == .tour, self.tourBeat == .chat else { return }
                        self.tourBeatInteractiveComplete = true; self.sound.play(.notification); self.onSpotlightRefresh?()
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
        }
    }

    public func goTo(stage target: ImmersiveStage, beat: TourBeat? = nil, playSound: Bool = true) {
        guard classicImport.phase != .importing, stage == target || !(model.handoff.isAwaiting || model.importer.requestingAccess || model.importer.authorizing) else { return }
        if target != .splash { ensureDeferredModelsStarted() }
        let currentPos = Self.presentationIndex(of: stage)
        let targetPos = Self.presentationIndex(of: target)
        let movingForward = targetPos >= currentPos
        let wasTour = (stage == .tour)
        let wasSplashOrTour = (stage == .splash || stage == .tour)
        expansionTask?.cancel(); expansionTask = nil
        tourTask?.cancel(); tourTask = nil
        stagePrepTask?.cancel(); stagePrepTask = nil
        isExpandingFromSplash = false
        isSplashGetStartedVisible = false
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

        if wasSplashOrTour && target != .splash && target != .tour {
            if wasTour { host?.stopTourDemos() }
            if target != .personalize {
                stagePrepTask = Task { [weak self] in
                    await self?.host?.cleanupTourWorkspaces(keepingDedicatedWindow: true)
                }
            }
        }

        if target != .agents {
            isAgentsInlineSignInActive = false
        }

        if target == .agents {
            host?.setPersonalizeBackgroundComposerHidden(false)
            model.agents.refresh(recheck: true)
            loadAgentIcons()
            refreshClaudeCLISignIn()
            // task-owner: one read of the providers' sign-ins for the stage shown; it ends with the read.
            Task { [model] in await model.agents.source?.onboardingSignIn?.refresh() }
        } else if target == .importData {
            host?.setPersonalizeBackgroundComposerHidden(false)
            if model.importer.phase == .idle { model.importer.detect() }
        } else if target == .personalize {
            stagePrepTask = Task { [weak self] in
                guard let self else { return }
                await self.host?.preparePersonalizeStage()
                guard !Task.isCancelled, self.stage == .personalize else { return }
                self.model.makeItYours.syncChoicesFromSource()
                self.host?.previewWorkStyle(self.model.makeItYours.choices.workStyle)
                self.host?.setPersonalizeBackgroundComposerHidden(true)
                self.onStageChange?(.personalize, self.tourBeat)
            }
        } else if target == .tour {
            host?.setPersonalizeBackgroundComposerHidden(false)
            runCurrentTourBeat()
        } else {
            host?.setPersonalizeBackgroundComposerHidden(false)
            if target == .welcomeCard, !model.agents.loaded {
                model.agents.refresh(recheck: false)
            }
        }

        if target == .splash {
            isSplashGetStartedVisible = false
            splashReplayNonce += 1
            splashPreviewStartedForCurrentLaunch = true
            startSplashLivePreviewCapture()
        } else {
            splashPreviewStartedForCurrentLaunch = false
            splashPreviewTask?.cancel()
            splashPreviewTask = nil
        }

        recordStageTransition(to: target, isStart: false)
        onStageChange?(stage, tourBeat)
    }

    /// Advances to the next beat/stage. When `respectGate` is true and the current beat has an
    /// incomplete required action, fires a tactile shake + flash nudge instead of advancing.
    public func advance(respectGate: Bool = true) {
        if stage == .splash {
            if respectGate, !isSplashGetStartedVisible { return }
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
                goToNextStage()
            }
            return
        }
        if stage == .importData {
            if classicImport.phase == .importing { return }
            let importer = model.importer
            if importer.justStarted || importer.isImporting || importer.phase == .detecting || importer.requestingAccess || importer.authorizing {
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
        goToNextStage()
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
        // On Beat 4 (notification step), shake the ring around `checkout-api` while waiting for
        // the click; swallow silently while the `"1 new message"` spotlight finishes before `Next`.
        if stage == .tour, tourBeat == .jumpBack {
            if !isBeat4WorkspaceRevealed { sound.play(.nudge); onNotificationRingShake?() }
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
        // Never allow stepping back during Splash, the interactive Live Tour demo, or an awaited OS prompt.
        if stage == .splash || stage == .tour || model.handoff.isAwaiting { return }
        if stage == .importData {
            if classicImport.phase == .importing || model.importer.isImporting { return }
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
        if let prev = previousActiveStage(before: stage), prev != .splash, prev != .tour {
            goTo(stage: prev)
        }
    }

    public func setTourBeat(_ beat: TourBeat, playEntrySound: Bool = true) {
        expansionTask?.cancel()
        expansionTask = nil
        tourTask?.cancel()
        tourTask = nil
        stagePrepTask?.cancel()
        stagePrepTask = nil
        isExpandingFromSplash = false
        isSplashGetStartedVisible = false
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
        stagePrepTask?.cancel()
        stagePrepTask = nil
        isExpandingFromSplash = false
        isSplashGetStartedVisible = false
        isAgentsInlineSignInActive = false
        completedShortcuts = []
        tourBeatInteractiveComplete = false
        tourStatusHint = nil
        nudgeMessage = nil
        stagePrepTask = Task { [weak self] in
            guard let self else { return }
            await self.host?.cleanupTourWorkspaces(keepingDedicatedWindow: true)
            guard !Task.isCancelled else { return }
            self.stagePrepTask = nil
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
            case "focusLocation":
                onShortcutHUDFlash?("⌘ L", "Focus Search", 560)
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
        // Enforce exact single-step progression (⌘D -> ⌘L -> URL -> ⇧⌘D -> ⌃`):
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

    public func completeJumpBackSpotlight() {
        guard stage == .tour, tourBeat == .jumpBack, isBeat4WorkspaceRevealed, !tourBeatInteractiveComplete else { return }
        tourBeatInteractiveComplete = true; onSpotlightRefresh?()
    }

    public func finish(completed: Bool) {
        guard classicImport.phase != .importing else { return }
        cancelInFlightWork()
        if completed { sound.play(.finale) }
        recordFinish(completed: completed); onRequestClose?(completed)
    }

    /// The welcome screen's Import from Classic or Use as Terminal: onboarding closes as Skip does, and the app runs
    /// the choice once the window is the person's again.
    public func leave(for intent: ImmersiveExitIntent) {
        guard classicImport.phase != .importing else { return }
        host?.requestAfterOnboarding(intent)
        finish(completed: false)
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
                    guard let self, self.stage == .tour, self.tourBeat == .jumpBack, !self.isBeat4WorkspaceRevealed else { return }
                    self.nudgeMessage = nil; self.tourStatusHint = "Switched to checkout-api."
                    self.sound.play(.granted); self.onSpotlightRefresh?()
                }
                guard !Task.isCancelled, self.stage == .tour, self.tourBeat == .jumpBack else { return }
                self.onSpotlightRefresh?(); sound.play(.notification)
            }
        }
    }

    private func startPermissionWatcher() {
        permissionWatchTask?.cancel()
        permissionWatchTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let perms = self.model.computerUse.permissions
                let acc = perms.accessibility
                let scr = perms.screenRecording
                // Only chime on an active live permission grant while on the Permissions stage,
                // never on initial async hydration from `cua.permissions` after Splash settles.
                if self.stage == .permissions, self.hasPrimedPermissionWatcher, !perms.isReading,
                   (acc && !self.lastKnownAccessibility) || (scr && !self.lastKnownScreenRecording) {
                    self.sound.play(.granted)
                }
                if !perms.isReading {
                    self.lastKnownAccessibility = acc
                    self.lastKnownScreenRecording = scr
                    if self.stage == .permissions || acc || scr {
                        self.hasPrimedPermissionWatcher = true
                    }
                }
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

    public func probeClassicImportIfNeeded() { classicImportRunner.probeIfNeeded(host: host) }
    public func startClassicImport() { classicImportRunner.start(host: host, sound: sound) }

    public func refreshClaudeCLISignIn() {
        // task-owner: one background read of ~/.claude.json oauthAccount; ends immediately after file read.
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
