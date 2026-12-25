import AppKit
@testable import CmuxNextApp
import CmuxNextTestSupport
import struct CmuxNextBridge.TourSidebar
import CmuxNextDesign
@testable import CmuxNextOnboarding
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Verifies Theater Window geometry, collection behavior, and child surface locking.
@MainActor
@Suite(.closesItsWindows) struct ImmersiveWindowLockTests {
    @Test func notificationRaisesOnlyTheDemoWorkspaceAndKeepsTheOtherRowsInOrder() {
        let ids = ["dark-mode", "webapp", "checkout-api", "docs-site"]
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        func rows(_ names: [String]) -> [SidebarSection] {
            [SidebarSection(kind: .machine(machine), nodes: names.map { .workspace(SidebarWorkspace(id: WorkspaceID($0), title: $0)) })]
        }
        let original = rows(["personal"] + ids)
        let before = TourSidebar(members: Set(ids), first: nil)
        let notified = TourSidebar(members: Set(ids), first: "checkout-api")
        #expect(before.applying(to: original) == rows(ids))
        let shown = notified.applying(to: original)
        #expect(shown == rows(["checkout-api", "dark-mode", "webapp", "docs-site"]))
        #expect(notified.applying(to: shown) == shown)
        #expect(before.applying(to: original) == rows(ids))
        #expect(original == rows(["personal"] + ids))
    }

    @Test func theaterAndChildCollectionBehaviorsAllowSpacesWhileBlockingTiling() {
        let theater = OnboardingWindowLock.theaterCollectionBehavior
        #expect(theater.contains(.managed))
        #expect(theater.contains(.fullScreenDisallowsTiling))
        #expect(!theater.contains(.stationary))
        #expect(!theater.contains(.ignoresCycle))
        #expect(!theater.contains(.canJoinAllSpaces))
        #expect(!theater.contains(.fullScreenPrimary))

        let child = OnboardingWindowLock.collectionBehavior
        #expect(child.contains(.ignoresCycle))
        #expect(child.contains(.fullScreenDisallowsTiling))
        #expect(!child.contains(.stationary))
        #expect(!child.contains(.canJoinAllSpaces))
        #expect(!child.contains(.fullScreenPrimary))
        #expect(!child.contains(.auxiliary))
    }

    @Test func theaterWindowAllowsMoveWhileLockingFixedSize() {
        let initial = NSRect(x: 120, y: 140, width: 1280, height: 760)
        let window = ImmersiveStageWindow(
            contentRect: initial,
            styleMask: [.borderless, .miniaturizable],
            backing: .buffered,
            defer: true,
            acceptsKey: false,
            isTheaterWindow: true
        )
        #expect(window.isMovable)
        #expect(!window.isMovableByWindowBackground)
        #expect(window.collectionBehavior == OnboardingWindowLock.theaterCollectionBehavior)
        #expect(window.frame == initial)

        var previousOrigins: [NSPoint] = []
        window.onTheaterDidMove = { [weak window] in
            if let window { previousOrigins.append(window.lockedFrame.origin) }
        }
        // Moving the Theater Window updates origin while preserving its exact fixed studio size.
        window.setFrame(NSRect(x: 240, y: 180, width: 500, height: 400), display: false)
        #expect(window.frame == NSRect(x: 240, y: 180, width: 1280, height: 760))

        window.setFrameOrigin(NSPoint(x: 310, y: 210))
        #expect(window.frame == NSRect(x: 310, y: 210, width: 1280, height: 760))

        #expect(previousOrigins == [initial.origin, NSPoint(x: 240, y: 180)])
        #expect(window.lockedFrame == window.frame)
        window.setContentSize(NSSize(width: 400, height: 300))
        #expect(window.frame == NSRect(x: 310, y: 210, width: 1280, height: 760))
    }

    @Test func theaterGeometryFitsStrictlyInsideVisibleFrameAndClampsBelowMenuBar() {
        let displays: [NSRect] = [
            NSRect(x: 0, y: 62, width: 1440, height: 813),   // MacBook 13"
            NSRect(x: 0, y: 62, width: 1512, height: 882),   // MacBook 14"
            NSRect(x: 0, y: 62, width: 2560, height: 1348),  // 27" QHD / 5K
            NSRect(x: 0, y: 0, width: 1024, height: 744),    // Small display
            NSRect(x: 2560, y: 0, width: 1440, height: 2536), // Portrait
        ]
        for visible in displays {
            let metrics = SplashStageGeometry.stageMetrics(visibleFrame: visible)
            #expect(visible.contains(metrics.stageFrame), "Theater Window fits inside visible desktop \(visible)")
            #expect(metrics.stageFrame.contains(metrics.showcaseAppRect), "Showcase fits inside Theater Window")
            #expect(metrics.stageFrame.contains(metrics.splashWindowAppKitRect), "Splash preview fits inside Theater Window")
            #expect(metrics.stageFrame.contains(metrics.topBandRect), "Tour top HUD fits inside Theater Window")
            #expect(metrics.stageFrame.contains(metrics.bottomBandRect), "Tour bottom HUD fits inside Theater Window")
        }

        let visible = NSRect(x: 0, y: 62, width: 1512, height: 882)
        let size = NSSize(width: 1331, height: 776)
        let draggedTooHigh = SplashStageGeometry.clampedTheaterOrigin(NSPoint(x: 100, y: 500), size: size, visibleFrame: visible)
        #expect(draggedTooHigh.y + size.height <= visible.maxY, "Theater Window top edge never slides under the Menu Bar")
    }

    @Test func tourCentersAllLayersOnWideAndOffsetDisplays() {
        let desktops = [
            NSRect(x: 0, y: 0, width: 5120, height: 1440),
            NSRect(x: -3440, y: 80, width: 3440, height: 1440),
            NSRect(x: -3439, y: -311, width: 3439, height: 1401),
            NSRect(x: 1920, y: -290, width: 2560, height: 800),
            NSRect(x: 0, y: -720, width: 3840, height: 720),
            NSRect(x: -5120, y: 39, width: 5120, height: 600),
            NSRect(x: 1512, y: 65, width: 6016, height: 3384),
            NSRect(x: 45, y: 0, width: 1511, height: 891),
            NSRect(x: 0, y: 0, width: 1920, height: 1050),
        ]
        for desktop in desktops {
            let metrics = SplashStageGeometry.stageMetrics(visibleFrame: desktop)
            let frame = metrics.stageFrame
            #expect(desktop.contains(frame))
            #expect(abs(frame.midX - desktop.midX) <= 0.5)
            #expect(abs(frame.midY - desktop.midY) <= 0.5)
            #expect(frame.width <= 1680)
            #expect(frame.height <= 1040)
            #expect(frame.width * 9 <= frame.height * 16)
            let personalize = SplashStageGeometry.personalizeAppRect(in: frame)
            let showcase = metrics.showcaseAppRect
            #expect(showcase.width <= showcase.height * 2.02)
            #expect(showcase.minY >= metrics.bottomBandRect.maxY)
            #expect(showcase.maxY <= metrics.topBandRect.minY)
            for layer in [metrics.topBandRect, showcase, metrics.bottomBandRect, metrics.splashWindowAppKitRect, personalize] {
                #expect(frame.contains(layer))
                #expect(abs(layer.midX - frame.midX) <= 0.5)
            }
            let local = NSRect(origin: .zero, size: frame.size)
            for layer in [metrics.terminalRectAppKit, metrics.splashWindowCSSRect] {
                #expect(local.contains(layer))
                #expect(abs(layer.midX - local.midX) <= 0.5)
            }
            #expect(metrics.splashWindowAppKitRect.minX - frame.minX == metrics.splashWindowCSSRect.minX)
            #expect(frame.maxY - metrics.splashWindowAppKitRect.maxY == metrics.splashWindowCSSRect.minY)
        }
    }

    @Test func tourKeepsAnExplicitDragUntilReset() {
        let desktop = NSRect(x: -5120, y: 40, width: 5120, height: 1440)
        let coordinator = TheaterWindowCoordinator()
        let centered = coordinator.currentStageFrame(for: nil, fallback: desktop)
        let moved = centered.offsetBy(dx: 103, dy: -36)
        coordinator.customOrigin = moved.origin
        #expect(coordinator.currentStageFrame(for: nil, fallback: desktop) == moved)
        coordinator.reset()
        #expect(coordinator.currentStageFrame(for: nil, fallback: desktop) == centered)
    }

    @Test func theaterChildAttachmentOrderKeepsOverlayAboveReattachedAppWindow() {
        let coordinator = TheaterWindowCoordinator()
        let backdrop = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 760), styleMask: [.borderless], backing: .buffered, defer: true)
        let appWindow = NSWindow(contentRect: NSRect(x: 140, y: 140, width: 1120, height: 680), styleMask: [.titled], backing: .buffered, defer: true)
        let overlay = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 760), styleMask: [.borderless], backing: .buffered, defer: true)
        defer {
            for win in [overlay, appWindow] where win.parent === backdrop { backdrop.removeChildWindow(win) }
        }

        // Simulate Import -> Personalize: `overlay` is already attached while `appWindow` re-attaches.
        backdrop.addChildWindow(overlay, ordered: .above)
        backdrop.addChildWindow(appWindow, ordered: .above)
        #expect(backdrop.childWindows == [overlay, appWindow])

        coordinator.enforceChildAttachmentOrder([appWindow, overlay], on: backdrop)
        #expect(backdrop.childWindows == [appWindow, overlay], "overlay (`Make cmux yours`) must stay strictly above `featuredAppWindow`")
    }

    @Test func stageWindowRejectsExternalMovesResizesAndCenter() {
        let initial = NSRect(x: 120, y: 140, width: 960, height: 640)
        let window = ImmersiveStageWindow(
            contentRect: initial,
            styleMask: [.borderless],
            backing: .buffered,
            defer: true,
            acceptsKey: false
        )
        #expect(!window.isMovable)
        #expect(!window.isMovableByWindowBackground)
        #expect(window.collectionBehavior == OnboardingWindowLock.collectionBehavior)
        #expect(window.frame == initial)

        window.setFrame(NSRect(x: 400, y: 300, width: 500, height: 400), display: false)
        #expect(window.frame == initial)

        window.setFrame(NSRect(x: 420, y: 320, width: 520, height: 420), display: false, animate: false)
        #expect(window.frame == initial)

        window.setFrameOrigin(NSPoint(x: 600, y: 500))
        #expect(window.frame == initial)

        window.setFrameTopLeftPoint(NSPoint(x: 600, y: 800))
        #expect(window.frame == initial)

        window.setContentSize(NSSize(width: 300, height: 200))
        #expect(window.frame == initial)

        window.center()
        #expect(window.frame == initial)

        let constrained = window.constrainFrameRect(NSRect(x: 0, y: 0, width: 320, height: 240), to: nil)
        #expect(constrained == initial)

        // Programmatic stage updates still land cleanly.
        let updated = NSRect(x: 80, y: 90, width: 1280, height: 720)
        window.setLockedFrame(updated, display: false)
        #expect(window.frame == updated)

        // External mutations after programmatic update are still blocked.
        window.setFrameOrigin(NSPoint(x: 900, y: 900))
        #expect(window.frame == updated)
    }

    @Test func enforceLockRestoresImmovabilityAndCollectionBehavior() {
        let initial = NSRect(x: 50, y: 60, width: 800, height: 600)
        let window = ImmersiveStageWindow(
            contentRect: initial,
            styleMask: [.borderless],
            backing: .buffered,
            defer: true,
            acceptsKey: false
        )
        window.isMovable = true
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.managed]

        let didCorrect = window.enforceLock()

        #expect(!didCorrect)
        #expect(!window.isMovable)
        #expect(!window.isMovableByWindowBackground)
        #expect(window.collectionBehavior == OnboardingWindowLock.collectionBehavior)
        #expect(window.frame == initial)
    }

    @Test func titlebarMouseDownDoesNotStartDragWhenWindowIsImmovable() {
        final class DragProbeWindow: NSWindow {
            var dragCalls = 0
            override func performDrag(with event: NSEvent) { dragCalls += 1 }
        }
        let window = DragProbeWindow(
            contentRect: NSRect(x: 100, y: 100, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isMovable = false
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 200, y: 380),
            modifierFlags: [],
            timestamp: 123.45,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ) else {
            Issue.record("failed to synthesize leftMouseDown event")
            return
        }
        WindowTitlebar.handleMouseDown(event, in: window)
        #expect(window.dragCalls == 0)
    }

    @Test func pointerPolicyBlocksContextAndAuxButtonsWhilePreservingRequiredClicks() {
        // Right-click, Control-click, and middle/side-button clicks are blocked on featured window,
        // featured child windows, and onboarding stage windows.
        for target in [
            OnboardingPointerPolicy.Target.featuredAppWindow,
            .featuredChildWindow,
            .stageWindow(allowContextMenu: false),
        ] {
            for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp, .rightMouseDragged,
                         .otherMouseDown, .otherMouseUp, .otherMouseDragged] {
                #expect(OnboardingPointerPolicy.shouldBlock(
                    type: type, modifiers: [], target: target,
                    stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
                ))
            }
            #expect(OnboardingPointerPolicy.shouldBlock(
                type: .leftMouseDown, modifiers: [.control], target: target,
                stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
            ))
        }

        // Unrelated user windows (e.g., a second cmux window on display 2) are never blocked.
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .rightMouseDown, modifiers: [], target: .unrelatedWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [.command], target: .unrelatedWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))

        // Stage windows allow plain left-clicks (Get Started, Skip, Back, Next, Personalize, Import).
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .stageWindow(allowContextMenu: false),
            stage: .personalize, beat: .chat, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        // Agents inline OAuth input allows context menu paste when enabled.
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .rightMouseDown, modifiers: [], target: .stageWindow(allowContextMenu: true),
            stage: .agents, beat: .chat, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
    }

    @Test func pointerPolicyAllowsBeat4WorkspaceClickAndBeat2OmnibarWhileBlockingAdjacentModifiers() {
        // Beat 4 (`jumpBack`): plain left-click (even with Caps Lock on) must work for clicking workspaces.
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [.capsLock], target: .featuredAppWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        // While the Beat 4 "1 new message" spotlight is playing, clicks and scrolls on the featured
        // window are swallowed so they cannot interrupt the spotlight or switch away from checkout-api,
        // while HUD buttons (Skip/Back/Mute) on stage windows stay clickable.
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false,
            isBeat4SpotlightInProgress: true
        ))
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .scrollWheel, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false,
            isBeat4SpotlightInProgress: true
        ))
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .stageWindow(allowContextMenu: false),
            stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false,
            isBeat4SpotlightInProgress: true
        ))
        // Adjacent modifier clicks on Beat 4 (Cmd/Option/Shift/Control) are blocked.
        for mods in [NSEvent.ModifierFlags.command, .option, .shift, .control] {
            #expect(OnboardingPointerPolicy.shouldBlock(
                type: .leftMouseDown, modifiers: mods, target: .featuredAppWindow,
                stage: .tour, beat: .jumpBack, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
            ))
        }

        // Beat 2 `visitWebsite`: plain left-click and Shift-click (omnibar text selection) work,
        // including on child windows like OmniboxSuggestionPanel.
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .shortcuts, nextRequiredShortcutID: "visitWebsite", isAnimatingSplashExpansion: false
        ))
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [.shift], target: .featuredAppWindow,
            stage: .tour, beat: .shortcuts, nextRequiredShortcutID: "visitWebsite", isAnimatingSplashExpansion: false
        ))
        #expect(!OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredChildWindow,
            stage: .tour, beat: .shortcuts, nextRequiredShortcutID: "visitWebsite", isAnimatingSplashExpansion: false
        ))
        // Cmd/Option/Control clicks remain blocked on Beat 2 `visitWebsite`.
        for mods in [NSEvent.ModifierFlags.command, .option, .control] {
            #expect(OnboardingPointerPolicy.shouldBlock(
                type: .leftMouseDown, modifiers: mods, target: .featuredAppWindow,
                stage: .tour, beat: .shortcuts, nextRequiredShortcutID: "visitWebsite", isAnimatingSplashExpansion: false
            ))
        }

        // Non-interactive beats (Beat 1, Beat 2 shortcut steps, Beat 3, Personalize, Splash) block featured clicks.
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .shortcuts, nextRequiredShortcutID: "splitRight", isAnimatingSplashExpansion: false
        ))
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .chat, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .tour, beat: .browser, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
        #expect(OnboardingPointerPolicy.shouldBlock(
            type: .leftMouseDown, modifiers: [], target: .featuredAppWindow,
            stage: .personalize, beat: .chat, nextRequiredShortcutID: nil, isAnimatingSplashExpansion: false
        ))
    }

    @Test func sidebarOnboardingLockAllowsPlainSwitchAndBlocksContextMenuRenameDragAndMultiSelect() {
        let model = SidebarModel()
        let wsID = WorkspaceID("checkout-api")
        let machine = SidebarMachine(id: MachineID("local"), name: "Local", kind: .local)
        model.sections = [
            SidebarSection(kind: .machine(machine), nodes: [.workspace(SidebarWorkspace(id: wsID, title: "checkout-api"))])
        ]
        let list = SidebarListView(model: model)
        list.contextMenuProvider = { _ in NSMenu(title: "Workspace") }

        #expect(!model.locksReorder)
        model.isOnboardingLocked = true
        #expect(model.locksReorder)

        // Plain single-click and rapid double-click (even with Caps Lock) still switch workspaces
        // and never open inline rename.
        #expect(list.workspacePress(wsID, flags: [], clicks: 1) == .shows)
        #expect(list.workspacePress(wsID, flags: [.capsLock], clicks: 1) == .shows)
        #expect(list.workspacePress(wsID, flags: [], clicks: 2) == .shows)

        // Control/Cmd/Shift/Option clicks do nothing (no context menu or multi-select).
        #expect(list.workspacePress(wsID, flags: [.control], clicks: 1) == .nothing)
        #expect(list.workspacePress(wsID, flags: [.command], clicks: 1) == .nothing)
        #expect(list.workspacePress(wsID, flags: [.shift], clicks: 1) == .nothing)
        #expect(list.workspacePress(wsID, flags: [.option], clicks: 1) == .nothing)

        // Context menu (`menu(for:)`) returns nil while onboarding-locked.
        if let rightClick = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ) {
            #expect(list.menu(for: rightClick) == nil)
        }

        // Clearing the lock restores normal behavior (double-click rename, reorder unlocked).
        model.isOnboardingLocked = false
        #expect(!model.locksReorder)
        #expect(list.workspacePress(wsID, flags: [], clicks: 2) == .renames)

        // Onboarding resize lock keeps the resting sidebar divider line visible while hiding hover highlights.
        let handle = SidebarResizeHandle(isLocked: { true })
        handle.restingLineWidth = 1
        #expect(handle.isLineVisible)
        handle.restingLineWidth = 0
        handle.setHovered(true)
        #expect(!handle.isLineVisible)
    }

    @Test func modalInvalidatesTheSidebarCursorAndRestoresResizingOnDismissal() throws {
        final class CursorWindow: NSWindow {
            var invalidations = 0
            override func invalidateCursorRects(for view: NSView) {
                if view is SidebarResizeHandle { invalidations += 1 }
                super.invalidateCursorRects(for: view)
            }
        }
        _ = NSApplication.shared
        let window = CursorWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                  styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sidebar = SidebarContainerView(model: SidebarModel())
        let root = WindowRootView(sidebar: sidebar)
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let layer = WindowOverlayLayer(window: window)
        defer { layer.teardown(); window.close() }
        let handle = sidebar.handle
        let host = WindowOverlayHost.host(for: window)
        let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 224, y: 30),
                                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let before = window.invalidations
        let modal = host.present(NSView(frame: root.bounds), options: .dialog(dimsContent: false))
        #expect(window.invalidations > before)
        handle.mouseDown(with: press)
        #expect(!handle.isDragging)
        let during = window.invalidations
        modal.dismiss()
        #expect(window.invalidations > during)
        handle.mouseDown(with: press)
        #expect(handle.isDragging)
        handle.endDrag()
    }

    @Test func immersiveOnboardingHoldsBackgroundCookieSyncAndRestoresOnExit() async {
        var applied: [Bool] = []
        let gate = OnboardingCookieSyncGate(heldForImmersive: true) { paused in
            applied.append(paused)
        }
        #expect(gate.isPaused)

        // Launch settings enabling cookie sync stay held until onboarding finishes (no early start).
        await gate.setPausedBySetting(false)
        #expect(gate.isPaused)
        #expect(applied.isEmpty)

        // Finishing onboarding immediately resumes background cookie sync when settings allow it.
        gate.setHeldForImmersive(false)
        await gate.waitForTransitions()
        #expect(!gate.isPaused)
        #expect(applied == [false])

        // Re-opening onboarding pauses background sync again; turning off the setting mid-onboarding
        // keeps it paused after onboarding closes.
        gate.setHeldForImmersive(true)
        await gate.waitForTransitions()
        #expect(gate.isPaused)
        #expect(applied == [false, true])

        await gate.setPausedBySetting(true)
        gate.setHeldForImmersive(false)
        await gate.waitForTransitions()
        #expect(gate.isPaused)
        #expect(applied == [false, true])
    }
}
