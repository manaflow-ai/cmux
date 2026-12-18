import AppKit
@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextImportCards
import CmuxNextImportSuggestions
@testable import CmuxNextOnboarding
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// cmux 2.0 first-launch onboarding (``FirstLaunchOnboarding``) and in-onboarding cmux Classic import:
/// - Every shipping channel (updating from an earlier NEXT build, or fresh install) opens v2.0 onboarding once,
///   independent of classic/v1 first-run keys; an update from classic never does (``FirstLaunchClassicUpgradeTests``).
/// - Finishing or skipping marks `onboarding.v2.finished` and wakes the post-onboarding launch steps
///   (`untilImmersiveOnboardingFinished()`).
/// - Demo workspace sweeping closes only IDs created by the tour (persisted across crashes) and never
///   deletes a person's real workspace even if named like a demo (`webapp`, `~`).
/// - Stage 4 (`Import`) probes cmux Classic metadata-only and runs the consented import cleanly.
@MainActor @Suite(.serialized)
struct FirstLaunchOnboardingTests {
    private func withTempDefaults(_ label: String, _ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "FirstLaunchOnboardingTests.\(label).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    @Test(arguments: [
        "com.cmuxterm.app",
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.nightly.cmux-next-stable",
        "com.cmuxterm.app.rc",
        "com.cmuxterm.app.staging",
    ])
    func everyShippingChannelOpensOnceEvenWithClassicAndV1DefaultsSet(bundleID: String) async throws {
        try await withTempDefaults("shipping") { defaults in
            // Simulate an upgrader from classic or an earlier NEXT build with every v1 marker set.
            defaults.set("ended", forKey: FirstRunSetup.stateKey)
            defaults.set(true, forKey: OnboardingWindowPresenter.agentsShownKey)
            defaults.set(true, forKey: OnboardingWindowPresenter.historyShownKey)

            let build = BuildIdentity(bundleID: bundleID, bundledTag: nil)
            let isShipping = FirstLaunchOnboarding.isShippingChannel(build, isDebugBuild: false)
            #expect(isShipping, "\(bundleID) should be treated as shipping")

            let first = FirstLaunchOnboarding.Facts(
                finished: FirstLaunchOnboarding(defaults: defaults).isFinished,
                shipping: isShipping,
                steps: .standard
            )
            #expect(FirstLaunchOnboarding.opensAtLaunch(first))

            FirstLaunchOnboarding(defaults: defaults).markFinished()
            let second = FirstLaunchOnboarding.Facts(
                finished: FirstLaunchOnboarding(defaults: defaults).isFinished,
                shipping: isShipping,
                steps: .standard
            )
            #expect(!FirstLaunchOnboarding.opensAtLaunch(second))
        }
    }

    @Test(arguments: [
        "com.cmuxterm.app.debug",
        "com.cmuxterm.app.debug.next",
        "com.cmuxterm.app.debug.pr-123",
        "com.cmuxterm.app.staging.pr-123",
        "com.cmuxterm.app.nightly.side-try-cmux-1a2b3c",
        "com.cmuxterm.app.nightly.side-pr-79608-1a2b3c",
        "com.cmuxterm.app.nightly.side-fresh-1a2b3c-f9a8b7c",
        "com.cmuxterm.app.rc.side-try-1a2b3c",
        "com.cmuxterm.app.nightly.pr-123",
        "com.cmuxterm.app.rc.pr-123",
    ])
    func devSideInstanceAndTaggedBuildsStayOffUnlessOptedIn(bundleID: String) throws {
        let build = BuildIdentity(bundleID: bundleID, bundledTag: nil)
        let isShipping = FirstLaunchOnboarding.isShippingChannel(build, isDebugBuild: false)
        #expect(!isShipping, "\(bundleID) should not auto-open onboarding")

        #expect(!FirstLaunchOnboarding.opensAtLaunch(.init(finished: false, shipping: isShipping, steps: .standard)))
        #expect(FirstLaunchOnboarding.opensAtLaunch(.init(finished: false, shipping: isShipping, steps: .firstRun)))
    }

    @Test(arguments: [
        "com.cmuxterm.app",
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.nightly.cmux-next-stable",
        "com.cmuxterm.app.rc",
        "com.cmuxterm.app.staging",
    ])
    func debugCompilesAndExtraShippedTagsStayOffUnlessOptedIn(bundleID: String) throws {
        let plain = BuildIdentity(bundleID: bundleID, bundledTag: nil)
        #expect(!FirstLaunchOnboarding.isShippingChannel(plain, isDebugBuild: true), "DEBUG compile of \(bundleID) should not auto-open")
        #expect(!FirstLaunchOnboarding.opensAtLaunch(.init(finished: false, shipping: false, steps: .standard)))
        #expect(FirstLaunchOnboarding.opensAtLaunch(.init(finished: false, shipping: false, steps: .firstRun)))

        let tagged = BuildIdentity(bundleID: bundleID, bundledTag: "pr-999")
        #expect(!FirstLaunchOnboarding.isShippingChannel(tagged, isDebugBuild: false), "extra CMUX_TAG on \(bundleID) should not auto-open")
    }

    @Test func appEnvironmentGatesFirstLaunchOnboardingByBuildKind() async throws {
        try await withTempDefaults("app-env") { defaults in
            let sideLaunch = LaunchIdentity(bundleID: "com.cmuxterm.app.nightly.side-try-cmux-1a2b3c", tag: nil, socketPath: "/tmp/side.sock")
            var sideEnv = AppEnvironment.current([:], arguments: ["cmux"], launch: sideLaunch)
            sideEnv.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: nil)
            #expect(!sideEnv.immersiveOnboarding, "side-instance copy of NIGHTLY must not auto-open onboarding")

            var sideOptIn = AppEnvironment.current([:], arguments: ["cmux", "--onboarding"], launch: sideLaunch)
            sideOptIn.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: nil)
            #expect(sideOptIn.immersiveOnboarding, "explicit --onboarding still opens immersive onboarding on dev/side builds")

            let nightlyLaunch = LaunchIdentity(bundleID: "com.cmuxterm.app.nightly", tag: nil, socketPath: "/tmp/nightly.sock")
            var debugNightly = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            debugNightly.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: true, classicSessions: nil)
            #expect(!debugNightly.immersiveOnboarding, "DEBUG compile must not auto-open onboarding even on a shipping bundle id")

            var releaseNightly = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            releaseNightly.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: nil)
            #expect(releaseNightly.immersiveOnboarding, "Release shipping channel still auto-opens onboarding on first launch")
        }
    }

    @Test func backgroundAutomationAndVoiceOverSuppressLaunchWithoutMarkingFinished() async throws {
        try await withTempDefaults("suppress") { defaults in
            let base = FirstLaunchOnboarding.Facts(finished: false, shipping: true, steps: .standard)
            #expect(FirstLaunchOnboarding.opensAtLaunch(base))

            var skipped = base; skipped.steps = .none
            #expect(!FirstLaunchOnboarding.opensAtLaunch(skipped))
            var noAct = base; noAct.noActivate = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(noAct))
            var testWin = base; testWin.testWindow = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(testWin))
            var behind = base; behind.relaunchBehind = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(behind))
            var copy = base; copy.secondCopy = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(copy))
            var vo = base; vo.screenReader = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(vo))

            #expect(!FirstLaunchOnboarding(defaults: defaults).isFinished)
        }
    }

    @Test func classicUpgradeSkipsOnboardingAndMarksRestorePending() async throws {
        try await withTempDefaults("classic-upgrade") { defaults in
            let onboarding = FirstLaunchOnboarding(defaults: defaults)
            let base = FirstLaunchOnboarding.Facts(finished: false, shipping: true, steps: .standard)
            #expect(FirstLaunchOnboarding.opensAtLaunch(base))
            var upgrade = base
            upgrade.classicUser = true
            #expect(!FirstLaunchOnboarding.opensAtLaunch(upgrade))

            onboarding.recordClassicUpgrade()
            #expect(onboarding.isClassicUpgrade)
            #expect(onboarding.isFinished)
            #expect(onboarding.classicRestorePending)
            onboarding.recordClassicRestored()
            #expect(!onboarding.classicRestorePending)
        }
    }

    @Test func classicUpgradeOnlyAutoDetectsFromPreTwoLaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("session-com.cmuxterm.app.nightly.json"))

        let oldSuite = "FirstLaunchOnboardingTests.version-gate-old.\(UUID().uuidString)"
        let oldDefaults = try #require(UserDefaults(testSuiteName: oldSuite))
        defer { oldDefaults.removePersistentDomain(forName: oldSuite) }
        oldDefaults.set("1.9.9", forKey: "onboarding.v2.lastLaunchVersion")
        #expect(FirstLaunchOnboarding(defaults: oldDefaults).classicUpgrade(steps: .standard, classicSessions: directory, currentVersion: "2.0.0"))

        let newSuite = "FirstLaunchOnboardingTests.version-gate-new.\(UUID().uuidString)"
        let newDefaults = try #require(UserDefaults(testSuiteName: newSuite))
        defer { newDefaults.removePersistentDomain(forName: newSuite) }
        newDefaults.set("2.0.0", forKey: "onboarding.v2.lastLaunchVersion")
        #expect(!FirstLaunchOnboarding(defaults: newDefaults).classicUpgrade(steps: .standard, classicSessions: directory, currentVersion: "2.0.1"))
    }

    @Test func classicSessionProbeRecognizesStableSave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("session-com.cmuxterm.app.json"))
        #expect(FirstLaunchOnboarding.classicSessionExists(in: directory))
    }

    @Test func classicSessionProbeIgnoresNextAndTaggedBuildSaves() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for bundle in ["com.cmuxterm.app.nightly.cmux-next", "com.cmuxterm.app.debug", "com.cmuxterm.app.staging.pr-123"] {
            try Data().write(to: directory.appendingPathComponent("session-\(bundle).json"))
        }
        #expect(!FirstLaunchOnboarding.classicSessionExists(in: directory))
    }

    @Test func classicSessionProbeRecognizesOnlyShippingClassicChannels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for bundle in ["com.cmuxterm.app.nightly", "com.cmuxterm.app.rc", "com.cmuxterm.app.staging"] {
            let file = directory.appendingPathComponent("session-\(bundle)-previous.json")
            try Data().write(to: file)
            #expect(FirstLaunchOnboarding.classicSessionExists(in: directory))
            try FileManager.default.removeItem(at: file)
        }
    }

    @Test func finishingImmersiveOnboardingMarksV2DoneAndWakesWaiters() async throws {
        try await withTempDefaults("finish") { defaults in
            let services = AppServices(environment: AppEnvironment.current([:], arguments: ["cmux"]))
            services.onboarding.firstLaunchDefaults = defaults

            #expect(!FirstLaunchOnboarding(defaults: defaults).isFinished)
            #expect(!services.onboarding.immersiveFinishedThisLaunch)

            // When no controller is presented, untilImmersiveOnboardingFinished returns immediately.
            await services.onboarding.untilImmersiveOnboardingFinished()

            services.onboarding.immersiveOnboardingDidFinish(completed: true)

            #expect(FirstLaunchOnboarding(defaults: defaults).isFinished)
            #expect(services.onboarding.immersiveFinishedThisLaunch)
            await services.onboarding.untilImmersiveOnboardingFinished()
        }
    }

    @Test func demoWorkspaceSweepClosesOnlyRecordedDemoIDsNeverRealUserWorkspaces() async throws {
        try await withTempDefaults("sweep") { defaults in
            let adapter = FakeImmersiveAdapter()
            // Pre-populate a real user workspace whose name matches a demo name (`webapp`) and a crashed demo ID.
            adapter.workspaces = [
                ImmersiveWorkspaceSummary(id: "user-real-webapp", displayName: "webapp"),
                ImmersiveWorkspaceSummary(id: "user-real-home", displayName: "~"),
                ImmersiveWorkspaceSummary(id: "crashed-demo-1", displayName: "checkout-api"),
            ]
            adapter.currentWorkspaceID = "user-real-webapp"
            defaults.set(["crashed-demo-1"], forKey: ImmersiveDemoWorkspaceTracker.demoWorkspacesKey)

            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            host.captureOriginalWorkspaceIfNeeded()
            #expect(host.originalWorkspaceID == "user-real-webapp", "a real workspace named webapp must still be captured")

            // Before daemon/restore is ready, sweep does not wipe persisted crashed demo IDs.
            adapter.ready = false
            await host.sweepExistingDemoWorkspaces()
            #expect(adapter.closedWorkspaceIDs.isEmpty)
            #expect(defaults.stringArray(forKey: ImmersiveDemoWorkspaceTracker.demoWorkspacesKey) == ["crashed-demo-1"])

            // Once ready, sweep closes only the recorded demo ID and clears the key.
            adapter.ready = true
            await host.sweepExistingDemoWorkspaces()
            #expect(adapter.closedWorkspaceIDs == ["crashed-demo-1"])
            #expect(adapter.workspaces.map(\.id) == ["user-real-webapp", "user-real-home"])
            #expect((defaults.stringArray(forKey: ImmersiveDemoWorkspaceTracker.demoWorkspacesKey) ?? []).isEmpty)
        }
    }

    @Test func classicImportInOnboardingTransitionsThroughProgressAndDone() async throws {
        try await withTempDefaults("classic-state") { defaults in
            let adapter = FakeImmersiveAdapter()
            adapter.classicAvailability = .available
            adapter.classicResult = .imported(workspaces: 3, settingsOnly: false, notice: "Workspaces from classic cmux are open.")
            adapter.classicProgressSteps = [0.33, 0.66, 1.0]

            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            adapter.workspaces = [ImmersiveWorkspaceSummary(id: "empty-first", displayName: "New Tab")]
            adapter.currentWorkspaceID = "empty-first"
            host.captureOriginalWorkspaceIfNeeded()
            #expect(host.originalWorkspaceID == "empty-first")

            let model = OnboardingModel(services: MockOnboardingServices(), step: .importData)
            let state = ImmersiveOnboardingState(model: model, host: host)
            state.probeClassicImportIfNeeded()
            await until { state.classicImport.phase == .available }
            #expect(state.classicImport.phase == .available)

            state.startClassicImport()
            await until { state.classicImport.phase == .done }
            #expect(state.classicImport.workspaces == 3)
            #expect(!state.classicImport.settingsOnly)
            #expect(state.classicImport.progress == 1)
            #expect(host.originalWorkspaceID == nil, "importing classic workspaces keeps the revealed classic workspace active on exit")
        }
    }

    @Test func classicImportSurfacesClassicRunningAndFailuresForRetry() async throws {
        try await withTempDefaults("classic-running") { defaults in
            let adapter = FakeImmersiveAdapter()
            adapter.classicAvailability = .available
            adapter.classicResult = .classicRunning(notice: "cmux (classic) is open.")

            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .importData), host: host)
            state.probeClassicImportIfNeeded()
            await until { state.classicImport.phase == .available }

            state.startClassicImport()
            await until { state.classicImport.phase == .classicRunning }
            #expect(state.classicImport.message == "cmux (classic) is open.")

            // Retrying after quitting classic imports cleanly.
            adapter.classicResult = .imported(workspaces: 2, settingsOnly: false, notice: nil)
            state.startClassicImport()
            await until { state.classicImport.phase == .done }
            #expect(state.classicImport.workspaces == 2)
        }
    }

    @Test func beat2FocusLocationUsesCmdLAndTargetsRightPane() async throws {
        let step = ImmersiveOnboardingState.shortcutOrder[1]
        #expect(step.id == "focusLocation")
        #expect(step.keys == "⌘L")
        #expect(step.label == "Focus Search")
        #expect(!ImmersiveOnboardingState.shortcutOrder.contains { $0.id == "openBrowser" || $0.keys.contains("⇧⌘L") })

        try await withTempDefaults("beat2-cmd-l") { defaults in
            let adapter = FakeImmersiveAdapter()
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: true
            )
            window.isReleasedWhenClosed = false
            adapter.window = window
            adapter.chatPane = "chat-pane"
            adapter.mountedPanes = ["chat-pane"]

            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            // Pressing Cmd+L right after Cmd+D while the right pane has not mounted yet must never target chat-pane.
            host.performTourShortcut("focusLocation")
            #expect(adapter.performedActions.isEmpty)

            // Once the right split pane mounts, the retry focuses it and runs focusLocation against right-pane.
            adapter.mountedPanes = ["chat-pane", "right-pane"]
            await until { adapter.performedActions.contains { $0.id == "focusLocation" && $0.paneID == "right-pane" } }
            #expect(adapter.focusedPaneIDs.contains("right-pane"))
            #expect(!adapter.performedActions.contains { $0.paneID == "chat-pane" })
            host.shortcutTask?.cancel()
        }
    }

    @Test func mobileQRCodeValidatesCloudFlagURLAndFallsBackToAppStore() {
        #expect(ImmersiveOnboardingQRCode.mobileAppStoreURL == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(OnboardingFeatureFlags().mobileQRURL == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(
            ImmersiveOnboardingQRCode.validatedURL("https://apps.apple.com/us/app/cmux/id9999999999")
                == "https://apps.apple.com/us/app/cmux/id9999999999"
        )
        #expect(ImmersiveOnboardingQRCode.validatedURL(nil) == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(ImmersiveOnboardingQRCode.validatedURL("   ") == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(ImmersiveOnboardingQRCode.validatedURL("http://insecure.example.com") == "https://apps.apple.com/us/app/cmux/id6783338052")
        #expect(ImmersiveOnboardingQRCode.validatedURL("javascript:alert(1)") == "https://apps.apple.com/us/app/cmux/id6783338052")
    }

    @Test func classicImportDialogUsesNativeNeutralSheetAndImportStageSkipsClassicProbe() async throws {
        let preview = ClassicImportPreview(
            counts: ClassicImportReply.Preview(workspaces: 3, browserTabs: 1),
            bundleID: "com.cmuxterm.app",
            savedAt: 1,
            classicRunning: false
        )
        let spec = preview.dialogSpec()
        #expect(spec.usesNeutralSheetStyle)
        #expect(!spec.usesTransientMaterial)
        #expect(!spec.leadsWithIcon)
        #expect(spec.cancelButton?.title == ClassicImportPreviewStrings.notNow)
        #expect(spec.defaultButton?.id == ClassicImportPreview.importButton)

        try await withTempDefaults("no-inline-classic") { defaults in
            let adapter = FakeImmersiveAdapter()
            adapter.classicAvailability = .available
            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .importData), host: host)
            state.goTo(stage: .importData)
            #expect(state.classicImport.phase == .idle)
        }
    }

    @Test func recoverFeaturedWindowCallsAdapterEnsureOnboardingWindowWhenMissing() async throws {
        try await withTempDefaults("recover-window") { defaults in
            let adapter = FakeImmersiveAdapter()
            let recovered = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: true
            )
            recovered.isReleasedWhenClosed = false
            adapter.window = nil
            adapter.recoveredWindow = recovered

            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            let result = await host.recoverFeaturedWindow()
            #expect(result === recovered)
            #expect(adapter.ensureWindowCalls == 1)
        }
    }

    @Test func splashEnterIsBlockedUntilGetStartedButtonIsVisible() async throws {
        try await withTempDefaults("splash-enter-gate") { defaults in
            let adapter = FakeImmersiveAdapter()
            let host = ImmersiveOnboardingHostImpl(adapter: adapter, opticalRegistry: OpticalScalerRegistry(), defaults: defaults)
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .importData), host: host)
            state.start(at: .splash, deferSplashPreview: true)
            #expect(!state.isSplashGetStartedVisible)

            // Pressing Enter before the Get Started button appears must not skip Splash.
            state.advance(respectGate: true)
            #expect(state.stage == .splash)
            #expect(!state.isExpandingFromSplash)

            // Once Get Started is visible on screen, Enter begins the tour expansion.
            state.notifySplashGetStartedVisible()
            #expect(state.isSplashGetStartedVisible)
            state.advance(respectGate: true)
            #expect(state.isExpandingFromSplash)
            state.cancelInFlightWork()
        }
        // WebKit-driven Splash cues must fire on their exact visual frame via `playCue`, never pre-scheduled ahead on CoreAudio.
        #expect(!OnboardingSoundEngine.splashScheduledCues.contains(.textBreak))
        #expect(!OnboardingSoundEngine.splashScheduledCues.contains(.logoSwoosh))
    }

    @Test func newMessageSpotlightComputesWindowCircleAndHonorsBounds() {
        let pane = NSRect(x: 240, y: 0, width: 520, height: 700)
        let windowSize = CGSize(width: 1280, height: 760)
        let circle = NewMessageSpotlightCircle.compute(
            domRect: CGRect(x: 380, y: 28, width: 92, height: 18),
            viewportSize: CGSize(width: 520, height: 700),
            paneRectInWindow: pane,
            windowSize: windowSize
        )
        #expect(circle != nil)
        #expect(abs((circle?.center.x ?? 0) - 666) < 0.5)
        #expect(abs((circle?.center.y ?? 0) - 663) < 0.5)
        #expect(circle?.radius == 62)

        // Narrow "New" badge clamps to comfortable minimum clear-core radius (48pt).
        let narrow = NewMessageSpotlightCircle.compute(
            domRect: CGRect(x: 160, y: 30, width: 26, height: 16),
            viewportSize: CGSize(width: 240, height: 700),
            paneRectInWindow: NSRect(x: 240, y: 0, width: 240, height: 700),
            windowSize: windowSize
        )
        #expect(narrow?.radius == 48)

        // Off-pane element (scrolled above viewport) is rejected cleanly.
        let offscreen = NewMessageSpotlightCircle.compute(
            domRect: CGRect(x: 380, y: -40, width: 92, height: 18),
            viewportSize: CGSize(width: 520, height: 700),
            paneRectInWindow: pane,
            windowSize: windowSize
        )
        #expect(offscreen == nil)
    }

    @Test func newMessageSpotlightOverlayAnimatesInAndDismissesCleanly() {
        let overlay = NewMessageSpotlightOverlay()
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 760)
        let circle = NewMessageSpotlightCircle(center: CGPoint(x: 660, y: 660), radius: 62)

        #expect(!overlay.isActive)
        #expect(overlay.rootLayer.isHidden)

        overlay.present(circle: circle, in: bounds, reduceMotion: false, autoDismiss: false)
        #expect(overlay.isActive)
        #expect(!overlay.rootLayer.isHidden)
        #expect(overlay.currentCircle == circle)

        // Duplicate present while already active never jumps or overrides the locked center.
        let shifted = NewMessageSpotlightCircle(center: CGPoint(x: 660, y: 632), radius: 62)
        overlay.present(circle: shifted, in: bounds, reduceMotion: false, autoDismiss: false)
        #expect(overlay.isActive)
        #expect(overlay.currentCircle == circle)

        // Interruptible dismiss transitions inactive cleanly.
        overlay.dismiss(animated: false)
        #expect(!overlay.isActive)
        #expect(overlay.rootLayer.isHidden)
        #expect(overlay.currentCircle == nil)

        // Reduced-motion spotlight invokes the optional bloom hook immediately and keeps prominent contrast constants.
        #expect(NewMessageSpotlightOverlay.scrimAlpha >= 0.80)
        #expect(NewMessageSpotlightOverlay.featherWidth <= 32)
        var bloomed = 0
        overlay.present(circle: circle, in: bounds, reduceMotion: true, autoDismiss: false) { bloomed += 1 }
        #expect(bloomed == 1)
        overlay.dismiss(animated: false)

        // Beat 4 Next stays gated after workspace reveal until spotlight finishes, and Tour advances past Agents straight to Permissions.
        let model = OnboardingModel(services: MockOnboardingServices(), step: .makeItYours)
        let state = ImmersiveOnboardingState(model: model, host: nil)
        #expect(!state.activeStages.contains(.agents))
        #expect(state.nextActiveStage(after: .tour) == .permissions)
        state.goTo(stage: .tour, beat: .jumpBack)
        #expect(!state.isBeat4WorkspaceRevealed)
        #expect(!state.tourBeatInteractiveComplete)
        state.tourStatusHint = "Switched to checkout-api."
        #expect(state.isBeat4WorkspaceRevealed)
        #expect(state.isCurrentBeatGated)
        state.completeJumpBackSpotlight()
        #expect(state.tourBeatInteractiveComplete)
        #expect(!state.isCurrentBeatGated)
        state.cancelInFlightWork()
    }

    @Test func nativeClickCursorTargetsSidebarPlusAndInvokesMouseDown() async {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 760)
        let metrics = SplashSidebarMetrics(
            dividerX: 222, sidebarWidth: 222, toggleCenterX: 98, toggleCenterY: 22, toggleSvgSize: 16,
            backCenterX: 126, backCenterY: 22, forwardCenterX: 150, forwardCenterY: 22, arrowSvgSize: 14,
            plusCenterX: 196, plusCenterY: 22, plusSvgSize: 14, searchCenterX: 196, searchCenterBottomY: 22,
            searchSvgSize: 14, avatarCenterX: 28, avatarCenterBottomY: 22, avatarDiameter: 24, avatarInitial: "L",
            chiefRowTopY: 48, chiefRowHeight: 30, homeIconCenterX: 28, homeIconCenterY: 63, homeIconSvgSize: 16,
            chiefTextX: 46, webappRowTopY: 84, rowHeight: 30, rowGap: 4, rowFillLeftX: 8, rowFillWidth: 206,
            rowCornerRadius: 8, workspaceTextX: 18, titleFontSize: 13, titleFontFamily: nil
        )
        let target = NativeClickCursorOverlay.targetPoint(from: metrics, in: bounds)
        #expect(target == CGPoint(x: 196, y: 738))

        let outOfBounds = SplashSidebarMetrics(
            dividerX: 222, sidebarWidth: 222, toggleCenterX: 98, toggleCenterY: 22, toggleSvgSize: 16,
            backCenterX: 126, backCenterY: 22, forwardCenterX: 150, forwardCenterY: 22, arrowSvgSize: 14,
            plusCenterX: 2, plusCenterY: 22, plusSvgSize: 14, searchCenterX: 196, searchCenterBottomY: 22,
            searchSvgSize: 14, avatarCenterX: 28, avatarCenterBottomY: 22, avatarDiameter: 24, avatarInitial: "L",
            chiefRowTopY: 48, chiefRowHeight: 30, homeIconCenterX: 28, homeIconCenterY: 63, homeIconSvgSize: 16,
            chiefTextX: 46, webappRowTopY: 84, rowHeight: 30, rowGap: 4, rowFillLeftX: 8, rowFillWidth: 206,
            rowCornerRadius: 8, workspaceTextX: 18, titleFontSize: 13, titleFontFamily: nil
        )
        #expect(NativeClickCursorOverlay.targetPoint(from: outOfBounds, in: bounds) == nil)

        let overlay = NativeClickCursorOverlay()
        var clickCount = 0
        await overlay.performClick(at: target!, in: bounds, backingScale: 2, reduceMotion: true) {
            clickCount += 1
        }
        #expect(clickCount == 1)
        overlay.dismiss(animated: false)
        #expect(!overlay.isActive)
        #expect(overlay.rootLayer.isHidden)
    }

    private func until(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }
}

@MainActor
private final class FakeImmersiveAdapter: ImmersiveOnboardingAppAdapter {
    let daemon = DaemonService()
    var settings: SettingsController? { nil }
    var workspaces: [ImmersiveWorkspaceSummary] = []
    var currentWorkspaceID: String?
    var closedWorkspaceIDs: [String] = []
    var ready = true
    var classicAvailability: ImmersiveClassicImportAvailability = .unavailable
    var classicResult: ImmersiveClassicImportResult = .nothingSaved
    var classicProgressSteps: [Double] = []
    var window: NSWindow?
    var recoveredWindow: NSWindow?
    var ensureWindowCalls = 0
    var mountedPanes: [String] = []
    var chatPane: String?
    var focusedPaneIDs: [String] = []
    var performedActions: [(id: String, paneID: String?)] = []

    func isAppAndDaemonReady() -> Bool { ready }
    func allWorkspaceSummaries() -> [ImmersiveWorkspaceSummary] { workspaces }
    func workspaceExists(_ id: String) -> Bool { workspaces.contains { $0.id == id } }
    func activeWorkspaceID() -> String? { currentWorkspaceID }
    func closeWorkspaces(_ ids: [String]) async {
        closedWorkspaceIDs.append(contentsOf: ids)
        let set = Set(ids)
        workspaces.removeAll { set.contains($0.id) }
    }
    func probeClassicImport() async -> ImmersiveClassicImportAvailability { classicAvailability }
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult {
        for step in classicProgressSteps { progress(step) }
        return classicResult
    }

    func existingBrowserEntry(_ tabID: String) -> BrowserEntry? { nil }
    func localBrowserTabIDs() -> [String] { [] }
    func browserTabCurrentURL(_ tab: TabModel) -> String { "" }
    func isStandInPane(_ paneID: PaneID) -> Bool { false }
    func paneHandle(id: String) -> PaneID? { nil }
    func hasAgentChatView(forTabID tabID: String) -> Bool { false }
    func ensureAgentChatView(forTabID tabID: String) {}
    func mountedPaneIDs() -> [String] { mountedPanes }
    func beginInstantCloseWorkspaces(_ ids: [String]) {}
    func reconcileWindowMembership() {}
    func realAppWindow() -> NSWindow? { window }
    func ensureOnboardingWindow() async -> NSWindow? {
        ensureWindowCalls += 1
        if window == nil { window = recoveredWindow }
        return window
    }
    func focusRealWindow() {}
    func sidebarWidth() -> CGFloat { 220 }
    func isSidebarHidden() -> Bool { false }
    func setSidebarVisible(_ visible: Bool, animated: Bool) {}
    func beat4TargetRowRectInWindow(workspaceID: String) -> NSRect? { nil }
    func setSidebarVisibleWorkspaceIDs(_ ids: Set<String>?) {}
    func setNewTabPrewarm(count: Int?) {}
    func makeOnboardingModel() -> OnboardingModel { OnboardingModel(services: MockOnboardingServices(), step: .importData) }
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? { nil }
    func setActionLock(active: Bool, allowedActionIDs: Set<String>, isInternalAllowed: @escaping @MainActor () -> Bool, onBlocked: (@MainActor () -> Void)?) {}
    func performAppAction(_ id: String, paneTargetID: String?, opensTerminal: Bool, urlArgument: String?) -> Bool {
        performedActions.append((id: id, paneID: paneTargetID))
        return true
    }
    func notifyOnboardingFinished(completed: Bool) {}
    func isShowingTopPage() -> Bool { false }
    func createDemoWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, command: String?) async -> String? { nil }
    func startQuietOptimisticWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, belowWorkspaceID: String?, hidePendingRow: Bool) -> (id: String, confirm: @MainActor () async -> String?) { ("demo", { nil }) }
    func selectWorkspace(_ id: String) {}
    func mountedWorkspaceID() -> String? { nil }
    func focusedOrFirstPaneID() -> String? { nil }
    func agentChatPaneID() -> String? { chatPane }
    func focusPane(_ paneID: String, refreshAttention: Bool) { focusedPaneIDs.append(paneID) }
    func promoteCurrentNewTabToChat() {}
    func paneTabInfos(inPaneID paneID: String?) -> (tabs: [(id: String, isPTY: Bool, isNewTab: Bool, isSettings: Bool)], pageTabIDs: [(id: String, isSettings: Bool)], selectedID: String?) { ([], [], nil) }
    func selectTab(_ id: String, inPaneID paneID: String?) {}
    func closeTabs(_ ids: [String], inPaneID paneID: String?) {}
    func openNewTabPage(inPaneID paneID: String?, reusingShown: Bool) {}
    func allAgentPaneViews() -> [NSView] { [] }
    func openAgentTab(inPaneID paneID: String) {}
    func openTerminalTab(inPaneID paneID: String, typing command: String?) {}
    func isCurrentTabNewTabPage(inPaneID paneID: String) -> Bool { false }
    func hasActiveAgentChatView() -> Bool { false }
    func callAgentChatScript(_ script: String, arguments: [String: Any], inPaneID paneID: String?, timeoutMs: Int) async -> Any? { nil }
    func openBrowserTab(inPaneID paneID: String, url: URL, splitRight: Bool, useWebKit: Bool, onSurface: @escaping @MainActor (String) -> Void) {}
    func sendCursorStep(action: String, session: String, target: String, x: Double?, y: Double?) {}
    func markCursorCompletedAndFadeOut(session: String) {}
}
