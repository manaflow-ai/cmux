import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextOnboarding
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Verifies that immersive onboarding windows stay immovable across direct drags, Mission Control,
/// Spaces, Stage Manager, macOS Window Tiling, and external Accessibility frame requests.
@MainActor
@Suite struct ImmersiveWindowLockTests {
    @Test func lockedCollectionBehaviorBlocksMissionControlSpacesAndTiling() {
        let behavior = OnboardingWindowLock.collectionBehavior
        #expect(!behavior.contains(.canJoinAllSpaces))
        #expect(behavior.contains(.fullScreenAuxiliary))
        #expect(behavior.contains(.stationary))
        #expect(behavior.contains(.ignoresCycle))
        #expect(behavior.contains(.fullScreenDisallowsTiling))
        #expect(!behavior.contains(.fullScreenPrimary))
        #expect(!behavior.contains(.auxiliary))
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
