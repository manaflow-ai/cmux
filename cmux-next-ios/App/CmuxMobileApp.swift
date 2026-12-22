import CmuxConversationUI
#if DEBUG
import CmuxMobileAgentChat
#endif
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileResources
import CmuxMobileSentry
import CmuxMobileShell
import CmuxMobileVoice
#if DEBUG
import CmuxMobileTerminal
import os
#endif
import SwiftUI

@main
struct CmuxMobileApp: App {
    /// Push registration and notification taps (CmuxMobileShell).
    @UIApplicationDelegateAdaptor(CmuxMobileAppDelegate.self) private var appDelegate
    @State private var auth: CmuxMobileAuthModel
    /// Unclean-exit sentinel, MetricKit and the foreground resource sampler (docs/OBSERVABILITY.md, "Resources").
    @State private var resources: ResourceObservability
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Launch to first interaction (LaunchMarks): dyld, static initializers and UIKit's start end here.
        LaunchMarks.shared.mark("app_init")
        #if DEBUG
        // `CMUX_MOBILE_BENCH_WIPE=1` (the tab grid's stress bench): the app's data container is emptied
        // before anything reads it, as if the app were installed fresh, so a launch over data an earlier
        // launch left can be told from one without it.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_BENCH_WIPE"] == "1" { BenchDataWipe.run() }
        #endif
        // Crashes, app hangs and out-of-memory terminations to Sentry: first, so the crash handler covers the
        // rest of launch. Starts only with a DSN in the build and the policy's say-so (IOSSentryPolicy); the
        // account and the Share diagnostics choice move it later without a relaunch.
        IOSSentry.shared.launch(IOSSentryBuild(config: .current))
        // First, so a launch that dies early still leaves its sentinel for the next one. Free disk space is not
        // sampled in App Store builds: the manifest's disk-space reason covers checks before a write, not telemetry.
        #if CMUX_MOBILE_APPSTORE
        let samplesDiskSpace = false
        #else
        let samplesDiskSpace = true
        #endif
        let resources = ResourceObservability(memoryWarnings: { MemoryPressure.shared.warnings }, includesDiskSpace: samplesDiskSpace)
        resources.start()
        _resources = State(initialValue: resources)
        // Latency, launch and usage windows follow the app in front (docs/OBSERVABILITY.md).
        ConnectTimeline.followApplicationState()
        // An update from the classic app (the same bundle id) left its Keychain items and
        // settings here: they are deleted once, before anything reads either, so this app
        // starts signed out instead of half-reading a classic session.
        ClassicLeftovers.cleanUpIfDue()
        // Settings and account saved under the pre-rename (cnx) names move first.
        LegacyStorage.migrate()
        #if DEBUG
        // `-cmux-mobile-seed-projection-era` (TerminalOriginalResetUITests): a phone that stored
        // Fit to Phone Off while projection was the default and has not run the reset yet.
        if CommandLine.arguments.contains("-cmux-mobile-seed-projection-era") {
            TerminalOriginalReset.seedProjectionEraForTesting()
        }
        // `-cmux-mobile-fresh-diagnostics-choice` (OnboardingDiagnosticsUITests): a phone that never answered
        // Share diagnostics, so setup offers its page again.
        if CommandLine.arguments.contains("-cmux-mobile-fresh-diagnostics-choice") {
            DiagnosticsSharingMode.forgetChoiceForTesting()
        }
        #endif
        // Projection-era terminal choices give way to the original terminal, once.
        TerminalOriginalReset.runIfDue()
        // Predictive echo became off by default (2026-12-04): a stored "on" from before goes once,
        // before the settings or a terminal read it.
        CmuxMobilePreferences.migratePredictiveEchoDefault()
        #if !CMUX_MOBILE_PRODUCTION
        // Messages' own + menu and tapback art (ConversationSystemArt). Every shipping
        // build (Production, TestFlight/cmux INTERNAL, AppStore) carries no
        // PrivateFrameworks path (App Review 2.5.1) and draws them.
        var chatKitPath = "/System/Library/PrivateFrameworks/ChatKit.framework"
        #if targetEnvironment(simulator)
        if let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] { chatKitPath = root + chatKitPath }
        #endif
        ConversationSystemArt.bundle = Bundle(path: chatKitPath)
        #endif
        #if !DEBUG
        // Release and Production have no Developer page: remove any developer
        // setting (mock data, a scripted demo, relay only) an earlier Debug
        // or Demo install left in this container, before anything reads them.
        DeveloperOptions.removeStoredValues()
        #else
        // Developer switches (`devswitch.*`): an old key moves to its switch, and a launch argument's
        // value is stored so a later Settings pick or `cmux-dev://switch` link is not hidden behind it.
        DevSwitches.prepareAtLaunch()
        // The live performance dashboard's sampler (`perf.dashboard` switch; off does nothing).
        PerfDashboardSampler.shared.startIfRequested()
        // Each Mac's Workspaces list loads, phase by phase, in the container (verify/workspaces-list-speed.md).
        ListLoadReceipt.start()
        #endif
        // No audio messages while voice is hidden (UnfinishedFeature.voice, off in Release): Chief's
        // composers draw no record button. Read after the switches above, before any composer exists.
        ConversationAudioRecording.isOffered = UnfinishedFeature.voice.isEnabled()
        // The build's dev tag (Info.plist CmuxMobileDevTag, Debug configuration only): its cloud
        // requests carry `X-Cmux-Build-Space: dev:<slug>` so dev builds never share cloud data. A
        // Debug build (not Demo, which pairs with nightly Macs) without a usable tag refuses every
        // cloud call rather than reach nightly's data.
        #if DEBUG && !CMUX_MOBILE_DEMO
        let devBuild = true
        #else
        let devBuild = false
        #endif
        let auth = CmuxMobileAuthModel.live(
            environment: ProcessInfo.processInfo.environment,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            devTag: Bundle.main.object(forInfoDictionaryKey: "CmuxMobileDevTag") as? String,
            devBuild: devBuild
        )
        _auth = State(initialValue: auth)
        // A notification reply on a cold background launch signs in with it (no scene runs then).
        PushReplies.shared.auth = auth
        #if DEBUG
        // `-cmux-mobile-no-restore` (UI tests, rigs): open the lists on All Macs, no grouping.
        ShellLaunchOptions.clearListViewStateIfNotRestoring()
        // The fleet simulator step's reducemotion=1 proof (scripts/ci/cmux-next-ios-sim.sh reads
        // this line back from the simulator's log): what UIKit tells this process at launch.
        Logger(subsystem: "dev.cmux.mobile", category: "accessibility")
            .notice("launch: isReduceMotionEnabled=\(UIAccessibility.isReduceMotionEnabled, privacy: .public)")
        // The agent chat gallery's raw-record scenarios map as a live chat maps them.
        AcpmuxGalleryRecords.install()
        // Screenshot rig: CMUX_MOBILE_FEED_LIVE_FIXTURE=1 fills the Feed from a fixed Mac.
        LiveFeedFixture.shared.startIfRequested()
        // CMUX_MOBILE_FEED_TERMINAL_FIXTURE=1 (or =before): terminal agents' events from a fixed Mac.
        TerminalFeedFixture.shared.startIfRequested()
        // `-cmux-mobile-sheet-trace`: every presented sheet's top edge as drawn, per frame (PhotosPickerSlideUITests).
        SheetSlideTrace.startIfRequested()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
            #if DEBUG
            if BrowserEventsDemoRoot.isRequested {
                BrowserEventsDemoRoot()
            } else if TabHistoryDemoRoot.isRequested {
                TabHistoryDemoRoot()
            } else if BrowserPlacementDemoRoot.isRequested {
                BrowserPlacementDemoRoot()
            } else if BrowserOpenDefaultLiveDemoRoot.isRequested {
                BrowserOpenDefaultLiveDemoRoot()
            } else if BrowserSignInDemoRoot.isRequested {
                BrowserSignInDemoRoot()
            } else if PermissionsOnboardingDemoRoot.isRequested {
                PermissionsOnboardingDemoRoot()
            } else if RecoveryGalleryRoot.isRequested {
                RecoveryGalleryRoot()
            } else if AgentChatGalleryRoot.isRequested {
                AgentChatGalleryRoot(records: { AcpmuxGalleryRecords.events($0) })
            } else if PagedScreensGalleryRoot.isRequested {
                PagedScreensGalleryRoot()
            } else if PagedListLabRoot.isRequested {
                PagedListLabRoot()
            } else if SpinnerLabRoot.isRequested {
                SpinnerLabRoot()
            } else if CodeBoxesLabRoot.isRequested {
                CodeBoxesLabRoot()
            } else if ShellScreenSharingDemo.isRequested {
                ShellScreenSharingDemo()
            } else if ShellScreenSharingLink.isRequested {
                ShellScreenSharingLink()
            } else if TerminalFloodBenchRoot.isRequested {
                TerminalFloodBenchRoot()
            } else if TerminalResizeDemoRoot.isRequested {
                TerminalResizeDemoRoot()
            } else if AgentCLIHybridBenchRoot.isRequested {
                AgentCLIHybridBenchRoot()
            } else if TerminalDemoRoot.isRequested || DeveloperOptions.launchDemo == "terminal" {
                TerminalDemoRoot()
            } else {
                RootView(auth: auth, store: .mock(groupFolds: .standard))
            }
            #else
            // Release and Production: no sample data; live data fills it once signed in.
            RootView(auth: auth, store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], groupFolds: .standard))
            #endif
            }
            #if DEBUG
            // `CMUX_MOBILE_LAUNCH_MARKS=1`: the launch marks for LaunchTTIUITests.
            .overlay(alignment: .topLeading) { LaunchMarksProbe() }
            // `CMUX_MOBILE_ANNOUNCEMENT_PROBE=1`: what the toasts told VoiceOver (UpdatingToastUITests).
            .overlay(alignment: .topTrailing) { ToastAnnouncementsProbe() }
            #endif
            .modifier(ChiefCallCover(
                controller: ChiefVoice.controller,
                scenePhase: scenePhase,
                accountID: auth.isSignedIn ? auth.user?.id : nil
            ))
            #if DEBUG
            // Rig: `-cmux-mobile-run-intent new-agent-chat` with CMUX_MOBILE_INTENT_MESSAGE runs the
            // App Shortcut's own perform() at launch, as the system would on a tap (a headless
            // simulator's Spotlight opens the app without running an app's intents).
            .task { await NewAgentChatIntent.runFromLaunchArguments() }
            #endif
        }
    }
}

/// The Action Button / Shortcuts Chief call over every root (ChiefVoiceIntents.swift).
private struct ChiefCallCover: ViewModifier {
    let controller: ChiefVoiceController
    let scenePhase: ScenePhase
    let accountID: String?

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: Binding(
                get: { controller.presented != nil },
                set: { if !$0 { controller.dismiss() } }
            )) {
                ChiefCallScreen(controller: controller)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                // Notes an earlier call saved go out when the app comes back.
                if phase == .active { Task { await controller.drainOutbox() } }
            }
            .task(id: accountID) {
                await controller.selectAccount(accountID)
            }
    }
}

#if DEBUG
import CmuxMobileTransport

/// Keeps the Rust link linked into debug builds so FFI breakage shows at build time.
private let linkDialerProbe: any MacLinkDialer = FFIMacLinkDialer(buildSpace: .success(nil))
#endif

#if DEBUG
/// Empties the app's own data container: Documents, Library (Caches, Application Support,
/// Preferences' persistent domain) and tmp. Prints what it removed.
enum BenchDataWipe {
    static func run() {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory())
        var files = 0
        for dir in ["Documents", "Library/Caches", "Library/Application Support", "tmp"] {
            let url = home.appendingPathComponent(dir)
            for item in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] {
                if let e = fm.enumerator(at: item, includingPropertiesForKeys: nil) { files += e.allObjects.count }
                files += 1
                try? fm.removeItem(at: item)
            }
        }
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        print("TABZOOM_BENCH_WIPE removed \(files) items")
    }
}
#endif
