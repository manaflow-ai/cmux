import AppKit
import CmuxWindowing
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A window on an external display must still be there after lock and unlock,
/// even though the connected displays never changed (issue #1620).
@Suite(.serialized, .exclusiveAppContext)
@MainActor
struct AppDelegateInactiveDisplayRecoveryTests {
    // MARK: fixtures

    private let builtInFrame = CGRect(x: 0, y: 0, width: 1_512, height: 982)
    private let builtInVisible = CGRect(x: 0, y: 0, width: 1_512, height: 944)
    // External monitor placed to the left of the built-in.
    private let externalFrame = CGRect(x: -1_920, y: 0, width: 1_920, height: 1_080)
    private let externalVisible = CGRect(x: -1_920, y: 0, width: 1_920, height: 1_055)

    private let onConsole = kCGSessionOnConsoleKey as String

    private var builtIn: AppDelegate.SessionDisplayGeometry {
        AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: builtInFrame,
            visibleFrame: builtInVisible
        )
    }

    private var external: AppDelegate.SessionDisplayGeometry {
        AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            stableID: "uuid:EXTERNAL",
            frame: externalFrame,
            visibleFrame: externalVisible
        )
    }

    private var externalSnapshot: SessionDisplaySnapshot {
        SessionDisplaySnapshot(
            displayID: 2,
            stableID: "uuid:EXTERNAL",
            frame: SessionRectSnapshot(externalFrame),
            visibleFrame: SessionRectSnapshot(externalVisible)
        )
    }

    private func testAppDelegate() -> AppDelegate {
        AppDelegate.shared ?? AppDelegate()
    }

    private func emptyWindowSnapshot() -> SessionWindowSnapshot {
        SessionWindowSnapshot(
            windowId: nil,
            frame: nil,
            display: nil,
            tabManager: SessionTabManagerSnapshot(selectedWorkspaceIndex: nil, workspaces: []),
            sidebar: SessionSidebarSnapshot(isVisible: true, selection: .tabs, width: nil),
            configFrames: nil
        )
    }

    private func makeWindow(_ appDelegate: AppDelegate) throws -> (windowId: UUID, window: CmuxMainWindow) {
        let windowId = appDelegate.createMainWindow(
            sessionWindowSnapshot: emptyWindowSnapshot(),
            shouldActivate: false
        )
        let window = try #require(appDelegate.mainWindow(for: windowId) as? CmuxMainWindow)
        window.orderFrontRegardless()
        return (windowId, window)
    }

    private func closeCreatedWindow(_ appDelegate: AppDelegate, windowId: UUID) {
        guard let window = appDelegate.mainWindow(for: windowId) else { return }
#if DEBUG
        let previousConfirmationHandler = appDelegate.debugCloseMainWindowConfirmationHandler
        appDelegate.debugCloseMainWindowConfirmationHandler = { _ in true }
        defer { appDelegate.debugCloseMainWindowConfirmationHandler = previousConfirmationHandler }
#endif
        window.animationBehavior = .none
        window.orderOut(nil)
        window.close()
    }

    /// Ends any open episode and drops the recovery pass it queued, so one
    /// test's lock cannot leak into the next.
    private func resetRecovery(_ appDelegate: AppDelegate) {
        appDelegate.inactiveDisplayRecovery = InactiveDisplayRecovery()
        appDelegate.updateInactiveDisplayRecoveryInteractionMonitor()
        NotificationQueue.default.dequeueNotifications(
            matching: Notification(
                name: AppDelegate.inactiveDisplayRecoveryNotification,
                object: appDelegate
            ),
            coalesceMask: Int(NotificationQueue.NotificationCoalescing([.onName, .onSender]).rawValue)
        )
    }

    private func resetDisplayChangeState(_ appDelegate: AppDelegate) {
        appDelegate.didObserveDisplayReconfigurationSinceReconcile = false
        appDelegate.isScreenChangeCaptureSuppressed = false
        appDelegate.screenChangeCaptureSuppressionSignature = nil
        appDelegate.screenChangeCaptureSuppressionSignatureGeneration = nil
        appDelegate.screenChangeReconcileRetryBudget = 0
        appDelegate.visibleFrameFitTopologyRetryBudget = 0
    }

    private func frameInsideLiveDisplay(_ appDelegate: AppDelegate) throws -> CGRect {
        let visible = try #require(appDelegate.currentDisplayGeometries().available.first).visibleFrame
        return CGRect(
            x: visible.minX + 40,
            y: visible.minY + 40,
            width: min(900, visible.width - 80),
            height: min(700, visible.height - 80)
        )
    }

    private func rememberedFrame(
        _ appDelegate: AppDelegate,
        windowId: UUID,
        signature: String
    ) -> CGRect? {
        appDelegate.windowConfigFrames[windowId]?.entry(for: signature)?.frame.cgRect
    }

    /// A small frame in the corner of the live display, so centering it on
    /// that display is a real move.
    private func cornerFrameInsideLiveDisplay(_ appDelegate: AppDelegate) throws -> CGRect {
        let visible = try #require(appDelegate.currentDisplayGeometries().available.first).visibleFrame
        return CGRect(x: visible.minX + 10, y: visible.minY + 10, width: 600, height: 450)
    }

    // MARK: the remembered frame survives the lock

    @Test
    func frameMacOSAppliesWhileLockedIsNotRemembered() throws {
        let appDelegate = testAppDelegate()
        let signature = try #require(appDelegate.currentDisplayConfigurationSignature())
        resetRecovery(appDelegate)
        resetDisplayChangeState(appDelegate)
        let (windowId, window) = try makeWindow(appDelegate)
        defer {
            resetRecovery(appDelegate)
            closeCreatedWindow(appDelegate, windowId: windowId)
            appDelegate.windowConfigFrames.removeValue(forKey: windowId)
            resetDisplayChangeState(appDelegate)
        }

        // The user places the window, then locks the screen.
        window.setFrame(try frameInsideLiveDisplay(appDelegate), display: false)
        let placedByUser = window.frame
        appDelegate.beginInactiveDisplayTransition()
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedByUser)

        // macOS moves the window behind the lock screen and an autosave runs.
        var moved = placedByUser
        moved.origin.x += 20
        moved.size.width -= 100
        window.setFrame(moved, display: false)
        let movedByMacOS = window.frame
        try #require(movedByMacOS != placedByUser)
        appDelegate.captureWindowConfigFrame(window, reason: "sessionSnapshot")
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedByUser)

        // Unlocked, but the recovery is still open.
        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: true)
        appDelegate.captureWindowConfigFrame(window, reason: "sessionSnapshot")
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedByUser)

        // The user drags a window: from here the frame is theirs again.
        appDelegate.finishInactiveDisplayRecoveryAfterUserPlacement()
        appDelegate.captureWindowConfigFrame(window, reason: "sessionSnapshot")
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == movedByMacOS)
    }

    @Test
    func recoveryNobodyAnswersStopsHoldingFramesOnceItsWindowPasses() throws {
        let appDelegate = testAppDelegate()
        let signature = try #require(appDelegate.currentDisplayConfigurationSignature())
        resetRecovery(appDelegate)
        resetDisplayChangeState(appDelegate)
        let (windowId, window) = try makeWindow(appDelegate)
        defer {
            resetRecovery(appDelegate)
            closeCreatedWindow(appDelegate, windowId: windowId)
            appDelegate.windowConfigFrames.removeValue(forKey: windowId)
            resetDisplayChangeState(appDelegate)
        }
        // A window that has already passed by the time anything asks.
        appDelegate.inactiveDisplayRecovery = InactiveDisplayRecovery(recoveryWindow: .zero)

        window.setFrame(try frameInsideLiveDisplay(appDelegate), display: false)
        let placedBeforeLock = window.frame
        appDelegate.beginInactiveDisplayTransition()
        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: true)

        // cmux stays in the background. A window manager resizes the window,
        // and no key press or click ever reaches the app.
        var resized = placedBeforeLock
        resized.origin.x += 20
        resized.size.width -= 100
        window.setFrame(resized, display: false)
        let placedAfterUnlock = window.frame
        try #require(placedAfterUnlock != placedBeforeLock)

        appDelegate.captureWindowConfigFrame(window, reason: "sessionSnapshot")
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedAfterUnlock)
        #expect(!appDelegate.inactiveDisplayRecovery.blocksFrameCapture)
    }

    /// On hardware macOS moved the window two seconds after the unlock, when
    /// the user may already be typing.
    @Test
    func typingRightAfterTheUnlockKeepsTheRecoveryOpen() {
        let appDelegate = testAppDelegate()
        resetRecovery(appDelegate)
        defer { resetRecovery(appDelegate) }

        appDelegate.beginInactiveDisplayTransition()
        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: true)
        // Nothing listens to input any more, and a late event changes nothing.
        #expect(appDelegate.inactiveDisplayRecoveryInteractionMonitor == nil)
        appDelegate.handleInputWhileSessionInactive(sessionDictionary: [onConsole: true])
        #expect(appDelegate.inactiveDisplayRecovery.isRecovering)

        appDelegate.finishInactiveDisplayRecoveryAfterUserPlacement()
        #expect(!appDelegate.inactiveDisplayRecovery.blocksFrameCapture)
    }

    @Test
    func inputOpensTheRecoveryWhenTheUnlockNotificationWasMissed() {
        let appDelegate = testAppDelegate()
        resetRecovery(appDelegate)
        defer { resetRecovery(appDelegate) }

        appDelegate.beginInactiveDisplayTransition()
        // Synthesized behind the lock screen, or while another user has the
        // console: neither shows that this user is back.
        appDelegate.handleInputWhileSessionInactive(
            sessionDictionary: [onConsole: true, "CGSSessionScreenIsLocked": true]
        )
        #expect(!appDelegate.inactiveDisplayRecovery.isRecovering)
        appDelegate.handleInputWhileSessionInactive(sessionDictionary: [onConsole: false])
        #expect(!appDelegate.inactiveDisplayRecovery.isRecovering)
        #expect(appDelegate.inactiveDisplayRecoveryInteractionMonitor != nil)

        appDelegate.handleInputWhileSessionInactive(sessionDictionary: [onConsole: true])
        #expect(appDelegate.inactiveDisplayRecovery.isRecovering)
        #expect(appDelegate.inactiveDisplayRecoveryInteractionMonitor == nil)
    }

    @Test
    func displayPlacementDuringARecoveryBecomesTheRememberedFrame() throws {
        let appDelegate = testAppDelegate()
        let signature = try #require(appDelegate.currentDisplayConfigurationSignature())
        let screen = try #require(NSScreen.screens.first)
        resetRecovery(appDelegate)
        resetDisplayChangeState(appDelegate)
        let (windowId, window) = try makeWindow(appDelegate)
        defer {
            resetRecovery(appDelegate)
            closeCreatedWindow(appDelegate, windowId: windowId)
            appDelegate.windowConfigFrames.removeValue(forKey: windowId)
            resetDisplayChangeState(appDelegate)
        }

        window.setFrame(try cornerFrameInsideLiveDisplay(appDelegate), display: false)
        let placedBeforeLock = window.frame
        appDelegate.beginInactiveDisplayTransition()
        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: true)
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedBeforeLock)

        // `cmux window display` runs before any input reaches the app.
        appDelegate.repositionPreservingSize(window, onto: screen)
        let placedByCommand = window.frame
        try #require(placedByCommand != placedBeforeLock)
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedByCommand)

        // The recovery is still open for frames nobody asked for.
        #expect(appDelegate.inactiveDisplayRecovery.isRecovering)
        var moved = placedByCommand
        moved.origin.x += 20
        window.setFrame(moved, display: false)
        try #require(window.frame != placedByCommand)
        appDelegate.captureWindowConfigFrame(window, reason: "sessionSnapshot")
        #expect(rememberedFrame(appDelegate, windowId: windowId, signature: signature) == placedByCommand)
    }

    @Test
    func wakeBehindTheLockScreenDoesNotOpenTheRecovery() {
        let appDelegate = testAppDelegate()
        resetRecovery(appDelegate)
        defer { resetRecovery(appDelegate) }

        appDelegate.beginInactiveDisplayTransition()
        #expect(appDelegate.inactiveDisplayRecovery.blocksFrameCapture)
        #expect(appDelegate.inactiveDisplayRecoveryInteractionMonitor != nil)

        // The displays wake to show the lock screen.
        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: false)
        #expect(!appDelegate.inactiveDisplayRecovery.isRecovering)

        appDelegate.markInactiveDisplayRecoveryReady(sessionIsActiveAndUnlocked: true)
        #expect(appDelegate.inactiveDisplayRecovery.isRecovering)
    }

    // MARK: the window goes back to its display

    @Test
    func windowMovedToTheBuiltInDisplayIsPutBackOnTheExternal() throws {
        let appDelegate = testAppDelegate()
        let displays = [builtIn, external]
        let signature = try #require(displays.displayConfigurationSignature())
        let (windowId, window) = try makeWindow(appDelegate)
        defer {
            closeCreatedWindow(appDelegate, windowId: windowId)
            appDelegate.windowConfigFrames.removeValue(forKey: windowId)
        }

        // Remembered on the external; macOS left it on the built-in.
        let externalWindowFrame = CGRect(x: -1_600, y: 200, width: 800, height: 500)
        appDelegate.windowConfigFrames[windowId] = SessionConfigFrameRing().upserting(
            SessionConfigFrameEntry(
                signature: signature,
                frame: SessionRectSnapshot(externalWindowFrame),
                display: externalSnapshot,
                lastUsedAt: 100
            )
        )
        window.setFrame(CGRect(x: 220, y: 160, width: 800, height: 500), display: false)
        try #require(displays.window(at: window.frame, hasLeft: external))

        let restoredAny = appDelegate.restoreWindowsMovedOffRememberedDisplay(
            for: signature,
            displays: (available: displays, fallback: builtIn)
        )

        #expect(restoredAny)
        #expect(!displays.window(at: window.frame, hasLeft: external))
        #expect(displays.window(at: window.frame, hasLeft: builtIn))
    }

    @Test
    func windowMovedOnItsOwnDisplayIsLeftAlone() throws {
        let appDelegate = testAppDelegate()
        let displays = [builtIn, external]
        let signature = try #require(displays.displayConfigurationSignature())
        let (windowId, window) = try makeWindow(appDelegate)
        defer {
            closeCreatedWindow(appDelegate, windowId: windowId)
            appDelegate.windowConfigFrames.removeValue(forKey: windowId)
        }

        // Remembered on the built-in, and still on it at another position.
        appDelegate.windowConfigFrames[windowId] = SessionConfigFrameRing().upserting(
            SessionConfigFrameEntry(
                signature: signature,
                frame: SessionRectSnapshot(CGRect(x: 60, y: 80, width: 800, height: 500)),
                display: SessionDisplaySnapshot(
                    displayID: 1,
                    stableID: "uuid:BUILTIN",
                    frame: SessionRectSnapshot(builtInFrame),
                    visibleFrame: SessionRectSnapshot(builtInVisible)
                ),
                lastUsedAt: 100
            )
        )
        window.setFrame(CGRect(x: 220, y: 160, width: 800, height: 500), display: false)
        let placed = window.frame

        let restoredAny = appDelegate.restoreWindowsMovedOffRememberedDisplay(
            for: signature,
            displays: (available: displays, fallback: builtIn)
        )

        #expect(!restoredAny)
        #expect(window.frame == placed)
    }
}
