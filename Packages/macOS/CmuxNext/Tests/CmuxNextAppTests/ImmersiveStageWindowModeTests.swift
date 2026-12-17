import AppKit
import CmuxNextPages
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// Onboarding is a normal, large window by default (people found the display-filling stage hard to leave and
/// felt rushed): a titled window the person moves, resizes and switches away from, its stage laid out from the
/// window's rect, every part can be skipped, and the welcome screen's ways out (Import from cmux Classic, Skip to
/// Terminal) close the walk.
@MainActor
@Suite struct ImmersiveStageWindowModeTests {
    @Test func windowIsTheDefaultAndFullScreenOnlyOnRequest() {
        #expect(ImmersiveStageMode(environment: [:]) == .window)
        #expect(ImmersiveStageMode(environment: ["CMUX_ONBOARDING_FULL_SCREEN": "0"]) == .window)
        #expect(ImmersiveStageMode(environment: ["CMUX_ONBOARDING_FULL_SCREEN": "1"]) == .fullScreen)
        #expect(ImmersiveStageMode.current == .window, "tests run without the comparison switch")
    }

    @Test func windowOpensLargeAndCenteredInsideTheVisibleDesktop() {
        let displays: [NSRect] = [
            NSRect(x: 0, y: 0, width: 1512, height: 944),       // 14-inch MacBook Pro, less Dock and menu bar
            NSRect(x: 0, y: 80, width: 3008, height: 1640),     // a 4K display at 1504-point scale
            NSRect(x: -1920, y: 0, width: 1920, height: 1055),  // a second display left of the main one
        ]
        for visible in displays {
            let frame = ImmersiveStageWindowGeometry.initialWindowFrame(visible: visible)
            #expect(visible.contains(frame), "\(frame) leaves \(visible)")
            #expect(abs(frame.midX - visible.midX) <= 1 && abs(frame.midY - visible.midY) <= 1)
            #expect(frame.width >= ImmersiveStageWindowGeometry.minimumWindowSize.width)
            #expect(frame.height >= ImmersiveStageWindowGeometry.minimumWindowSize.height)
            #expect(frame.width < visible.width && frame.height < visible.height, "a window, not the whole desktop")
        }
        // A display smaller than the minimum stage: the window fits the display.
        let tiny = NSRect(x: 0, y: 0, width: 1024, height: 700)
        #expect(ImmersiveStageWindowGeometry.initialWindowFrame(visible: tiny) == tiny)
    }

    @Test func stageSitsUnderTheTitleBarAndLeavesTheResizeEdgesUncovered() {
        let window = NSRect(x: 100, y: 50, width: 1400, height: 900)
        let stage = ImmersiveStageWindowGeometry.stageFrame(windowFrame: window)
        let inset = ImmersiveStageWindowGeometry.edgeInset
        #expect(stage.maxY == window.maxY - ImmersiveStageWindowGeometry.titlebarHeight, "the traffic lights stay uncovered")
        #expect(stage.minX == window.minX + inset && stage.maxX == window.maxX - inset)
        #expect(stage.minY == window.minY + inset)
        let local = ImmersiveStageWindowGeometry.stageRectInWindow(size: window.size)
        #expect(local.offsetBy(dx: window.minX, dy: window.minY) == stage)
    }

    @Test func everyStageBandFitsTheSmallestWindow() {
        let minimum = ImmersiveStageWindowGeometry.minimumWindowSize
        let window = NSRect(x: 0, y: 0, width: minimum.width, height: minimum.height)
        let stage = ImmersiveStageWindowGeometry.stageFrame(windowFrame: window)
        #expect(stage.size == ImmersiveStageWindowGeometry.minimumStageSize)
        let metrics = SplashStageGeometry.stageMetrics(screenFrame: stage, notchTop: 0)
        for rect in [metrics.topBandRect, metrics.showcaseAppRect, metrics.bottomBandRect, metrics.splashWindowAppKitRect] {
            #expect(stage.contains(rect), "\(rect) leaves the stage \(stage)")
        }
        #expect(!metrics.showcaseAppRect.intersects(metrics.topBandRect))
        #expect(!metrics.showcaseAppRect.intersects(metrics.bottomBandRect))
    }

    @Test func windowedStageNeverCoversTheMenuBarDockOrPanels() {
        typealias Layer = ImmersiveOnboardingController.StageLayer
        let levels = [Layer.backdrop, Layer.app, Layer.shield, Layer.tourHUD, Layer.overlay]
        #expect(levels.map(\.rawValue) == levels.map(\.rawValue).sorted(), "the stack keeps its order")
        for level in levels {
            #expect(level.rawValue > NSWindow.Level.normal.rawValue)
            #expect(level.rawValue < NSWindow.Level.modalPanel.rawValue)
            #expect(level.rawValue < NSWindow.Level.dock.rawValue && level.rawValue < NSWindow.Level.mainMenu.rawValue)
        }
    }

    @Test func stageWindowMovesResizesAndSkipsOnClose() {
        let initial = NSRect(x: 120, y: 140, width: 1300, height: 860)
        let window = ImmersiveStageWindow(
            contentRect: initial,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true,
            acceptsKey: false,
            locksGeometry: false
        )
        #expect(!window.locksGeometry)
        #expect(window.isMovable)
        #expect(window.collectionBehavior == [.fullScreenNone], "the green button zooms; no full-screen Space")
        var moves = 0
        window.onStageGeometryChange = { moves += 1 }

        let moved = NSRect(x: 300, y: 200, width: 1500, height: 900)
        window.setFrame(moved, display: false)
        #expect(window.frame == moved)
        #expect(!window.enforceLock(), "nothing pulls the person's window back")
        #expect(window.frame == moved)
        window.delegate?.windowDidResize?(Notification(name: NSWindow.didResizeNotification, object: window))
        window.delegate?.windowDidMove?(Notification(name: NSWindow.didMoveNotification, object: window))
        #expect(moves == 2)

        var closeRequests = 0
        window.onCloseRequest = { closeRequests += 1 }
        #expect(window.delegate?.windowShouldClose?(window) == false, "onboarding decides; the window never closes itself")
        #expect(closeRequests == 1)
    }

    @Test func lockedStageSurfacesStillIgnoreTheCloseCallback() {
        let window = ImmersiveStageWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true,
            acceptsKey: false
        )
        var moves = 0
        window.onStageGeometryChange = { moves += 1 }
        window.delegate?.windowDidMove?(Notification(name: NSWindow.didMoveNotification, object: window))
        #expect(moves == 0, "only the stage's own window reports the person's moves")
        #expect(window.locksGeometry)
    }

    @Test func welcomeWaysOutCloseTheWalkAsSkipDoes() async throws {
        for intent in ["importClassic", "terminal"] {
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .agents), host: nil)
            state.stage = .splash
            var closed: [Bool] = []
            state.onRequestClose = { closed.append($0) }
            let provider = ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
            _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "leave", "intent": .string(intent)],
                                        context: PageCallContext(page: "cmux.onboarding.immersive"))
            #expect(closed == [false], "\(intent) ends the walk unfinished, as Skip does")
        }
        let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .agents), host: nil)
        var closed: [Bool] = []
        state.onRequestClose = { closed.append($0) }
        let provider = ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
        _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "leave", "intent": "somewhereElse"],
                                    context: PageCallContext(page: "cmux.onboarding.immersive"))
        #expect(closed.isEmpty, "an unknown way out does nothing")
        _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "leave", "intent": "skipClassic"],
                                    context: PageCallContext(page: "cmux.onboarding.immersive"))
        #expect(closed.isEmpty, "unchecking the Import step's cmux Classic row never closes the walk")
        #expect(ImmersiveExitIntent(rawValue: "importClassic") == .importClassic)
        #expect(ImmersiveExitIntent(rawValue: "terminal") == .terminal)
    }

    /// Every part of the walk can be skipped on its own: each Live Tour beat goes to the next beat, the last beat
    /// and every later stage to the next stage, gate or no gate. Splash keeps Get Started and Skip.
    @Test func skipStepMovesPastEachPartWithoutDoingIt() async throws {
        func skipping(from stage: ImmersiveStage, beat: TourBeat = .chat) async throws -> ImmersiveOnboardingState {
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .agents), host: nil)
            state.stage = stage
            state.tourBeat = beat
            state.onRequestClose = { _ in }
            _ = try await ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
                .call("cmux.onboarding.immersive", params: ["action": "skipStep"], context: PageCallContext(page: "cmux.onboarding.immersive"))
            return state
        }
        let beats: [TourBeat] = [.chat, .shortcuts, .browser, .jumpBack]
        for (beat, next) in zip(beats, beats.dropFirst()) {
            let state = try await skipping(from: .tour, beat: beat)
            #expect(state.stage == .tour && state.tourBeat == next, "\(beat) skips to \(next)")
        }
        let lastBeat = try await skipping(from: .tour, beat: .jumpBack)
        #expect(lastBeat.stage != .tour, "the last beat skips out of the Tour")
        for stage in [ImmersiveStage.agents, .permissions, .importData, .personalize] {
            let state = try await skipping(from: stage)
            #expect(state.stage != stage, "\(stage) skips to the next stage")
            #expect(ImmersiveStage.presentationOrder.firstIndex(of: state.stage)! > ImmersiveStage.presentationOrder.firstIndex(of: stage)!)
        }
        #expect(try await skipping(from: .splash).stage == .splash, "Splash has Get Started and Skip")
    }

    /// The Import step offers cmux Classic's workspaces, checked unless the person unchecks it, and only while Classic
    /// left something to import; its answer (and the welcome's Import from cmux Classic) goes to the app's first-run
    /// setup at once, where the launch's import takes it in place of its dialog: checked imports with no dialog,
    /// unchecked imports nothing and says nothing.
    @Test func importStepClassicRowIsTheLaunchImportsAnswer() async throws {
        func want(_ on: Bool?, phase: ImmersiveClassicImportState.Phase) async throws -> ImmersiveOnboardingState {
            let state = ImmersiveOnboardingState(model: OnboardingModel(services: MockOnboardingServices(), step: .importData), host: nil)
            state.stage = .importData
            state.classicImport.phase = phase
            let provider = ImmersiveOnboardingPageProvider(state: state, surface: .overlay)
            let context = PageCallContext(page: "cmux.onboarding.immersive")
            if let on {
                _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "classicImportWanted", "on": .bool(on)], context: context)
            } else {
                _ = try await provider.call("cmux.onboarding.immersive", params: ["action": "classicImportWanted"], context: context)
            }
            return state
        }
        #expect(ImmersiveClassicImportState().wanted, "checked by default")
        #expect(try await want(nil, phase: .available).classicImport.wanted)
        #expect(try await want(false, phase: .available).classicImport.wanted == false)
        #expect(try await want(true, phase: .available).classicImport.wanted)
        for phase in [ImmersiveClassicImportState.Phase.unavailable, .alreadyImported, .checking] {
            #expect(try await want(false, phase: phase).classicImport.wanted, "\(phase): no row, so nothing changes")
        }

        let setup = FirstRunSetup(defaults: UserDefaults(suiteName: "ImmersiveStageWindowModeTests.\(UUID().uuidString)")!, skipsOnboarding: true)
        let exit = ImmersiveWelcomeExit()
        #expect(setup.onboardingClassicAnswer == nil, "onboarding never offered it: the launch's import asks as before")
        exit.request(.importClassic, setup: setup)
        #expect(setup.onboardingClassicAnswer == .accepted, "checked, or the welcome's button: import with no dialog")
        exit.request(.skipClassic, setup: setup)
        #expect(setup.onboardingClassicAnswer == .declined, "unchecked: nothing comes over and no dialog asks")
        #expect(setup.onboardingClassicAnswer.take() == .declined)
        #expect(setup.onboardingClassicAnswer == nil, "the launch's import takes it once")
        exit.request(.terminal, setup: setup)
        #expect(exit.intent == .terminal && setup.onboardingClassicAnswer == nil, "Skip to Terminal leaves the import's answer alone")
    }
}
