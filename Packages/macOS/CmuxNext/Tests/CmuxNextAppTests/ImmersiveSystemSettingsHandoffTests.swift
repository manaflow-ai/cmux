import AppKit
import CmuxNextBrowserImport
import CmuxNextPages
import CoreGraphics
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// Onboarding's hand-offs (Leo: "since it's in fullscreen, the 'allow' or whatever opens behind", "you set up
/// agent harness... it cant show up bc the borderless windows are blocking it"): every call that opens another
/// app, panel or permission alert steps the stage aside first (`OnboardingHandoffRouter`), the stage stays aside
/// while the person is there, and comes back when they return; the other app's window lands on onboarding's display.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ImmersiveSystemSettingsHandoffTests {
    private final class Presenter: OnboardingHandoffPresenter {
        var events: [String] = []
        /// What the inner service had done when the hand-off began (filled by the test).
        var onBegin: (() -> Void)?
        func handoffBegins(_ reason: OnboardingHandoffReason) {
            events.append("begin \(reason.rawValue)")
            onBegin?()
        }
        func handoffCompleted(_ reason: OnboardingHandoffReason) { events.append("done \(reason.rawValue)") }
        func handoffReturn() { events.append("return") }
    }

    // MARK: State machine

    @Test func beginYieldsOnceAndTheStageTakingKeyRestores() {
        var state = OnboardingHandoffState()
        #expect(state.allowsFloating)
        #expect(state.begin(.accessibility) == .yield, "the stack steps aside before System Settings opens")
        #expect(!state.allowsFloating)
        #expect(state.wait == OnboardingHandoffWait(reason: .accessibility, placement: .pending))
        #expect(state.begin(.screenRecording) == .none, "already aside: no second yield")
        #expect(state.reason == .screenRecording)
        #expect(state.stageTookKey() == .restore, "the person came back to onboarding")
        #expect(state.allowsFloating)
        #expect(state.wait == nil)
        #expect(state.stageTookKey() == .none)
    }

    @Test func completionEndsOnlyItsOwnHandoff() {
        var state = OnboardingHandoffState()
        _ = state.begin(.folderAccess)
        #expect(state.completed(.passwordAuthorization) == .none)
        #expect(state.completed(.folderAccess) == .restore)
    }

    @Test func theBoundRestoresOnlyWhenNothingTookOver() {
        var state = OnboardingHandoffState()
        _ = state.begin(.fullDiskAccess)
        #expect(state.nothingTookOver(appActive: false, stageKey: false) == .none, "System Settings is in front")
        #expect(state.nothingTookOver(appActive: true, stageKey: false) == .none, "a panel or the cmux window has key")
        #expect(state.nothingTookOver(appActive: true, stageKey: true) == .restore, "nothing opened: the stage comes back")
    }

    @Test func placementFollowsTheHandoff() {
        var state = OnboardingHandoffState()
        state.placed(.moved)
        #expect(state.placement == .pending, "no hand-off, no placement")
        _ = state.begin(.screenRecording)
        state.placed(.followed)
        #expect(state.wait?.placement == .followed)
        #expect(state.end() == .restore)
        _ = state.begin(.accessibility)
        #expect(state.placement == .pending, "each hand-off looks for its window again")
        #expect(state.end() == .restore)
        #expect(state.end() == .none)
    }

    // MARK: Placement math

    @Test func windowListRectFlipsAppKitFrames() {
        let primary = HandoffPlacementMath.windowListRect(CGRect(x: 0, y: 0, width: 1512, height: 982), primaryHeight: 982)
        #expect(primary == CGRect(x: 0, y: 0, width: 1512, height: 982))
        let external = HandoffPlacementMath.windowListRect(CGRect(x: 1512, y: 200, width: 3008, height: 1692), primaryHeight: 982)
        #expect(external == CGRect(x: 1512, y: 982 - 1892, width: 3008, height: 1692))
    }

    @Test func destinationCentersTheWindowOnOnboardingsDisplay() {
        let screen = CGRect(x: 1512, y: -910, width: 3008, height: 1692)
        let visible = CGRect(x: 1512, y: -872, width: 3008, height: 1654)
        let settings = CGRect(x: 300, y: 100, width: 723, height: 640)
        let target = HandoffPlacementMath.destination(for: settings, screen: screen, visible: visible)
        #expect(target != nil)
        if let target {
            let moved = CGRect(origin: target, size: settings.size)
            #expect(screen.contains(CGPoint(x: moved.midX, y: moved.midY)), "lands on onboarding's display")
            #expect(moved.minY >= visible.minY, "never under the menu bar")
            #expect(abs(moved.midX - visible.midX) <= 1)
        }
        let there = CGRect(x: 2000, y: -500, width: 723, height: 640)
        #expect(HandoffPlacementMath.destination(for: there, screen: screen, visible: visible) == nil, "already there")
        let tall = CGRect(x: 0, y: 0, width: 723, height: 3000)
        #expect(HandoffPlacementMath.destination(for: tall, screen: screen, visible: visible)?.y == visible.minY)
    }

    @Test func screenIndexFindsTheDisplayAWindowOpenedOn() {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: -910, width: 3008, height: 1692)]
        #expect(HandoffPlacementMath.screenIndex(of: CGRect(x: 300, y: 100, width: 723, height: 640), in: screens) == 0)
        #expect(HandoffPlacementMath.screenIndex(of: CGRect(x: 2000, y: -500, width: 723, height: 640), in: screens) == 1)
        #expect(HandoffPlacementMath.screenIndex(of: CGRect(x: -5000, y: 0, width: 10, height: 10), in: screens) == nil)
    }

    // MARK: Refocus never moves a window

    /// Leo: "focusing away from that display then clicking back onto it makes it jump". Resign (the stack drops to
    /// `.normal`) then become active again, with the stage on a second display: every window is back at its level,
    /// in place, its frame unchanged; only a change of stage or display asks for a layout.
    @Test func refocusAcrossTwoDisplaysRestoresLevelsWithoutMovingAWindow() {
        // The stage on a display right of the built-in one, the cmux window on the built-in display.
        let stageScreen = NSRect(x: 1512, y: -200, width: 3008, height: 1692)
        func window(_ frame: NSRect, level: NSWindow.Level) -> NSWindow {
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.setFrame(frame, display: false)
            window.level = level
            window.alphaValue = 0
            window.orderFrontRegardless()
            return window
        }
        let backdrop = window(stageScreen, level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        let overlay = window(stageScreen, level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 5))
        let app = window(NSRect(x: 200, y: 100, width: 1100, height: 720), level: .normal)
        defer { [backdrop, overlay, app].forEach { $0.orderOut(nil) } }
        let frames = [backdrop.frame, overlay.frame, app.frame]

        // Resign: the snapshot, then every window drops to `.normal` (focus went to the other display).
        let snapshot = StageLevelSnapshot([backdrop, overlay, app], stage: .permissions, screenFrame: stageScreen,
                                          ordered: [overlay, backdrop, app])
        [backdrop, overlay].forEach { $0.level = .normal }
        // Become active again: same stage, same display.
        #expect(snapshot.isCurrent(stage: .permissions, screenFrame: stageScreen))
        snapshot.restore()
        #expect(backdrop.level.rawValue == NSWindow.Level.statusBar.rawValue + 1)
        #expect(overlay.level.rawValue == NSWindow.Level.statusBar.rawValue + 5)
        #expect(app.level == .normal)
        #expect([backdrop.frame, overlay.frame, app.frame] == frames, "a refocus never moves a window")
        #expect(snapshot.entries.map(\.window) == [app, backdrop, overlay], "back to front")

        // A new stage or a new display is not a refocus: the caller lays the stage out instead.
        #expect(!snapshot.isCurrent(stage: .importData, screenFrame: stageScreen))
        #expect(!snapshot.isCurrent(stage: .permissions, screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982)))
    }

    /// Onboarding always opens on the user's main (primary) display regardless of pointer location.
    @Test func onboardingOpensOnThePrimaryDisplay() {
        let builtIn = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let studio = NSRect(x: 1512, y: -200, width: 3008, height: 1692)
        #expect(OnboardingScreen.primaryIndex(in: [builtIn, studio]) == 0)
        #expect(OnboardingScreen.primaryIndex(in: [studio, builtIn]) == 1)
        #expect(OnboardingScreen.primaryIndex(in: [studio]) == 0)
        #expect(OnboardingScreen.primaryIndex(in: []) == nil)
    }

    // MARK: Every hand-off takes the route

    @Test func allowStepsAsideBeforeSystemSettingsOpensAndTheAlertShows() {
        let services = MockOnboardingServices()
        let source = MockComputerUsePermissionSource(current: .none, helperAppURL: URL(fileURLWithPath: "/Applications/cmux Computer Use.app"))
        services.computerUseSource = source
        let model = OnboardingModel(services: services, step: .computerUse)
        let presenter = Presenter()
        var openedAtBegin: [ComputerUsePermissionPane]?
        presenter.onBegin = { openedAtBegin = source.opened }
        model.handoff.presenter = presenter
        model.computerUse.allow(.accessibility)
        model.computerUse.allow(.screenRecording)
        #expect(presenter.events == ["begin accessibility", "begin screenRecording"])
        #expect(openedAtBegin == [.accessibility], "each begins before its pane opens")
        #expect(source.opened == [.accessibility, .screenRecording])
    }

    @Test func noHandoffWhenAllowOpensNothing() {
        let services = MockOnboardingServices()
        services.computerUseSource = MockComputerUsePermissionSource(current: .none, helperAppURL: nil)
        let model = OnboardingModel(services: services, step: .computerUse)
        let presenter = Presenter()
        model.handoff.presenter = presenter
        model.computerUse.allow(.accessibility)
        #expect(presenter.events.isEmpty, "no helper: nothing opens, so the stage stays")
    }

    @Test func importsHandoffsTakeTheRoute() async {
        let services = MockOnboardingServices()
        let model = OnboardingModel(services: services, step: .importData)
        let presenter = Presenter()
        var openedAtBegin: [URL]?
        presenter.onBegin = { if openedAtBegin == nil { openedAtBegin = services.opened } }
        model.handoff.presenter = presenter
        model.importer.openFullDiskAccessSettings()
        #expect(openedAtBegin == [], "the stack steps aside before System Settings opens")
        #expect(services.opened == [.systemSettingsFullDiskAccess])
        let routed = OnboardingHandoffServices(services, router: model.handoff)
        _ = await routed.requestFolderAccess(for: .chrome)
        _ = await routed.authorizePasswordRead(reason: "test")
        routed.importFromFiles(into: nil)
        routed.importPasswordsFromCSV(into: nil)
        routed.openExternal(URL(fileURLWithPath: "/dev/null"))
        #expect(presenter.events == ["begin fullDiskAccess", "begin folderAccess", "done folderAccess",
                                     "begin passwordAuthorization", "done passwordAuthorization",
                                     "begin importFiles", "begin passwordCSV", "begin externalLink"])
    }

    @Test func runImportYieldsForKeychainAndFirefoxPromptsAndCompletesOnThrow() async throws {
        let services = MockOnboardingServices()
        let router = OnboardingHandoffRouter()
        let presenter = Presenter()
        router.presenter = presenter
        let routed = OnboardingHandoffServices(services, router: router)

        let allAvailable: [ImportDataKind: DataAvailability] = [
            .bookmarks: .available,
            .history: .available,
            .cookies: .available,
            .passwords: .available,
        ]
        let chrome = BrowserSourceProfile(
            browser: .chrome,
            directoryName: "Default",
            displayName: "Default",
            path: URL(fileURLWithPath: "/tmp/chrome-default"),
            availability: allAvailable
        )
        let firefox = BrowserSourceProfile(
            browser: .firefox,
            directoryName: "default-release",
            displayName: "Personal",
            path: URL(fileURLWithPath: "/tmp/firefox-default"),
            availability: allAvailable
        )
        let safari = BrowserSourceProfile(
            browser: .safari,
            directoryName: "Safari",
            displayName: "Safari",
            path: URL(fileURLWithPath: "/tmp/safari"),
            availability: allAvailable
        )

        #expect(!OnboardingHandoffServices.needsPromptHandoff(ImportPlan(items: [.init(profile: chrome, kinds: [.bookmarks, .history])])))
        #expect(!OnboardingHandoffServices.needsPromptHandoff(ImportPlan(items: [.init(profile: safari, kinds: [.cookies, .bookmarks])])))
        #expect(OnboardingHandoffServices.needsPromptHandoff(ImportPlan(items: [.init(profile: chrome, kinds: [.cookies])])))
        #expect(OnboardingHandoffServices.needsPromptHandoff(ImportPlan(items: [.init(profile: chrome, kinds: [.passwords])])))
        #expect(OnboardingHandoffServices.needsPromptHandoff(ImportPlan(items: [.init(profile: firefox, kinds: [.passwords])])))

        // Bookmarks-only import triggers no password/Keychain handoff.
        _ = try await routed.runImport(ImportPlan(items: [.init(profile: chrome, kinds: [.bookmarks])])) { _ in }
        #expect(presenter.events.isEmpty)

        // Cookie import triggers an awaited handoff that stays active until runImport finishes.
        services.holdsImport = true
        let task = Task {
            try await routed.runImport(ImportPlan(items: [.init(profile: chrome, kinds: [.cookies])])) { _ in }
        }
        let waitDeadline257 = ContinuousClock.now + .seconds(60)
        while services.importGate == nil, ContinuousClock.now < waitDeadline257 { await Task.yield() }
        if services.importGate == nil { Issue.record("timed out after 60 s waiting for: services.importGate == nil") }
        #expect(router.isAwaiting)
        #expect(router.isAwaiting(.passwordAuthorization))
        #expect(presenter.events == ["begin passwordAuthorization"])
        services.importGate?.resume()
        services.importGate = nil
        _ = try await task.value
        #expect(!router.isAwaiting)
        #expect(presenter.events == ["begin passwordAuthorization", "done passwordAuthorization"])

        // Cancellation/throwing inside during(...) always ends the awaited handoff.
        struct TestFailure: Error {}
        await #expect(throws: TestFailure.self) {
            try await router.during(.passwordAuthorization) {
                #expect(router.isAwaiting(.passwordAuthorization))
                throw TestFailure()
            }
        }
        #expect(!router.isAwaiting)
        #expect(presenter.events == [
            "begin passwordAuthorization", "done passwordAuthorization",
            "begin passwordAuthorization", "done passwordAuthorization",
        ])
    }

    @Test func inAppHandoffReasonsCoverEveryImportPromptAndPicker() {
        #expect(HandoffWindowMover.isInApp(.folderAccess))
        #expect(HandoffWindowMover.isInApp(.passwordAuthorization))
        #expect(HandoffWindowMover.isInApp(.importFiles))
        #expect(HandoffWindowMover.isInApp(.passwordCSV))
        #expect(!HandoffWindowMover.isInApp(.accessibility))
        #expect(!HandoffWindowMover.isInApp(.screenRecording))
        #expect(!HandoffWindowMover.isInApp(.fullDiskAccess))
        #expect(!HandoffWindowMover.isInApp(.checkout))
        #expect(!HandoffWindowMover.isInApp(.cmuxSignIn))
    }

    @Test func stageNavigationIsBlockedWhileAwaitingExternalPrompt() async {
        let services = MockOnboardingServices()
        let model = OnboardingModel(services: services, step: .importData)
        let state = ImmersiveOnboardingState(model: model, host: nil)
        state.goTo(stage: .importData, playSound: false)
        #expect(state.stage == .importData)

        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            await model.handoff.during(.passwordAuthorization) {
                for await _ in gate.stream { break }
            }
        }
        let waitDeadline307 = ContinuousClock.now + .seconds(60)
        while !model.handoff.isAwaiting, ContinuousClock.now < waitDeadline307 { await Task.yield() }
        if !model.handoff.isAwaiting { Issue.record("timed out after 60 s waiting for: !model.handoff.isAwaiting") }

        state.goTo(stage: .welcomeCard, playSound: false)
        #expect(state.stage == .importData, "cannot leave stage while an awaited prompt is open")
        state.goBack()
        #expect(state.stage == .importData, "cannot step back while an awaited prompt is open")

        gate.continuation.yield()
        gate.continuation.finish()
        await task.value
        #expect(!model.handoff.isAwaiting)

        state.goTo(stage: .welcomeCard, playSound: false)
        #expect(state.stage == .welcomeCard)
    }

    @Test func cancellingAndRetryingImportIgnoresStaleCompletion() async {
        let services = MockOnboardingServices()
        let chrome = BrowserSourceProfile(
            browser: .chrome,
            directoryName: "Default",
            displayName: "Default",
            path: URL(fileURLWithPath: "/tmp/chrome-default"),
            availability: [.bookmarks: .available]
        )
        services.sources = [BrowserSource(browser: .chrome, appURL: nil, profiles: [chrome])]
        services.holdsImport = true

        let model = OnboardingModel(services: services, step: .importData)
        model.importer.detect()
        let waitDeadline337 = ContinuousClock.now + .seconds(60)
        while model.importer.phase != .ready, ContinuousClock.now < waitDeadline337 { await Task.yield() }
        if model.importer.phase != .ready { Issue.record("timed out after 60 s waiting for: model.importer.phase != .ready") }

        // Start import #1 (blocks at importGate).
        model.importer.start()
        let waitDeadline341 = ContinuousClock.now + .seconds(60)
        while services.importGate == nil, ContinuousClock.now < waitDeadline341 { await Task.yield() }
        if services.importGate == nil { Issue.record("timed out after 60 s waiting for: services.importGate == nil") }
        let staleGate = services.importGate
        services.importGate = nil
        #expect(model.importer.isImporting)

        // Cancel #1 and immediately start retry #2.
        model.importer.cancel()
        #expect(model.importer.phase == .cancelled)
        model.importer.start()
        let waitDeadline350 = ContinuousClock.now + .seconds(60)
        while services.importGate == nil, ContinuousClock.now < waitDeadline350 { await Task.yield() }
        if services.importGate == nil { Issue.record("timed out after 60 s waiting for: services.importGate == nil") }
        let activeGate = services.importGate
        services.importGate = nil
        #expect(model.importer.isImporting)

        // Letting stale #1 unwind must NOT overwrite active #2's importing state.
        staleGate?.resume()
        for _ in 0..<5 { await Task.yield() }
        #expect(model.importer.isImporting)

        // Finishing active #2 transitions cleanly to finished.
        activeGate?.resume()
        let waitDeadline362 = ContinuousClock.now + .seconds(60)
        while model.importer.isImporting, ContinuousClock.now < waitDeadline362 { await Task.yield() }
        if model.importer.isImporting { Issue.record("timed out after 60 s waiting for: model.importer.isImporting") }
        #expect(model.importer.summary != nil)
    }

    /// Lucas's Cloud and Pricing Wall screens (flags `cloud`, `pricingWall`): signing in to cmux, a plan's checkout and
    /// the billing page open cmux.com in the browser, so the stage steps aside first, as for System Settings (Leo: "lucas
    /// also has some screens of cloud and billing so i assume there are similar things that apply there").
    @Test func cloudAndBillingTakeTheRoute() {
        let services = MockOnboardingServices()
        let model = OnboardingModel(services: services, step: .agents)
        let presenter = Presenter()
        var tripsAtBegin: [[String]] = []
        presenter.onBegin = { tripsAtBegin.append(services.accountTrips) }
        model.handoff.presenter = presenter
        model.account.signInToCmux()
        model.account.openBilling(plan: "next_pro")
        model.account.openBilling(plan: nil)
        #expect(presenter.events == ["begin cmuxSignIn", "begin checkout", "begin checkout"])
        #expect(tripsAtBegin == [[], ["signIn"], ["signIn", "checkout:next_pro"]], "the stack steps aside before the browser opens")
        #expect(services.accountTrips == ["signIn", "checkout:next_pro", "billing"])
    }

    @Test func immersivePricingYieldsForTheLiveAccountFlows() async throws {
        let model = OnboardingModel(services: MockOnboardingServices(), step: .agents)
        let state = ImmersiveOnboardingState(model: model, host: nil)
        let provider = ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
        let op = "cmux.onboarding.immersive"
        let scripted = PageCallContext(page: op)
        let click = PageCallContext(page: op, userGesture: true, gestureEvent: 1)
        var requestedPlan: String?
        var browserURLs: [URL] = []
        let (checkouts, checkoutReady) = AsyncStream<@MainActor (URL) -> Void>.makeStream()
        let (signIns, signInStarted) = AsyncStream<[OnboardingHandoffReason]>.makeStream()
        let stop = state.bindRuntimeFeatureFlags(
            read: { OnboardingFeatureFlags(pricingWall: true) }, isSignedIn: { false },
            refresh: {}, observe: { _ in {} }, recordExposure: { _ in },
            openBilling: { plan, open in
                requestedPlan = plan
                checkoutReady.yield(open)
                checkoutReady.finish()
            },
            signIn: {
                signInStarted.yield(model.handoff.log)
                signInStarted.finish()
            },
            openCheckoutURL: { url in
                #expect(model.handoff.log == [.checkout])
                browserURLs.append(url)
            }
        )
        defer { stop() }
        state.stage = .pricingWall

        await #expect(throws: PageError.self) {
            _ = try await provider.call(op, params: ["action": "openBilling", "plan": "next_pro"], context: scripted)
        }
        await #expect(throws: PageError.self) {
            _ = try await provider.call(op, params: ["action": "cmuxSignIn"], context: scripted)
        }
        #expect(requestedPlan == nil)
        _ = try await provider.call(op, params: ["action": "openBilling", "plan": "next_pro"], context: click)
        var checkoutAttempts = checkouts.makeAsyncIterator()
        let openCheckout = try #require(await checkoutAttempts.next())
        #expect(requestedPlan == "next_pro")
        #expect(model.handoff.log.isEmpty)
        let url = try #require(URL(string: "https://cmux.com/pricing"))
        openCheckout(url)
        #expect(browserURLs == [url])

        _ = try await provider.call(op, params: ["action": "cmuxSignIn"], context: click)
        var attempts = signIns.makeAsyncIterator()
        #expect(await attempts.next() == [.checkout, .cmuxSignIn])
    }

    /// The onboarding page runs no app action itself (no `cmux.app.action.run`): a screen reaches cmux.com, System
    /// Settings or a sign-in only through its provider's ops, which take the hand-off route.
    @Test func theOnboardingPageRunsNoActionOutsideTheRoute() {
        #expect(PageDescriptor.onboarding.actions.isEmpty)
        #expect(!PageDescriptor.onboarding.nativeOps.contains(PageNativeOp.actionRun))
    }

    @Test func agentSignInTakesTheRouteAndEndsWhenNoTabOpened() async {
        let signIns = MockAgentSignInSource()
        let router = OnboardingHandoffRouter()
        let presenter = Presenter()
        router.presenter = presenter
        let source = router.wrap(signIns)
        _ = await source?.signInAgent("nobody")
        #expect(presenter.events.first == "begin agentSignIn")
        #expect(router.log == [.agentSignIn])
    }

    /// The guard: a stage that opens another app, a panel or an alert itself (not through its services,
    /// which the router wraps) would open it behind the stack. Only the files below may, each reviewed.
    @Test func onboardingOpensNothingOutsideTheHandoffRoute() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CmuxNextOnboarding")
        // BrowserFolderAccess: the App's requestFolderAccess, routed (`.folderAccess`). ImmersiveStageHandoff: its debug open.
        let allowed: Set<String> = ["BrowserFolderAccess.swift", "ImmersiveStageHandoff.swift"]
        let pattern = try Regex(#"NSWorkspace\.shared\.open|openInForeground\(|openInBackground\(|openApplication|NSOpenPanel\(\)|NSSavePanel\(\)|runModal\(|NSAlert\(\)"#)
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", !allowed.contains(url.lastPathComponent) else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && line.contains(pattern) {
                offenders.append("\(url.lastPathComponent):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "route these through OnboardingHandoffRouter (OnboardingServices): \(offenders)")
        let model = try String(contentsOf: root.appendingPathComponent("Model/OnboardingModel.swift"), encoding: .utf8)
        #expect(!model.contains("StepModel(services: services"), "steps get the routed services, never the raw ones")
        #expect(!model.contains("source: services."), "steps get the routed sources, never the raw ones")
    }
}
