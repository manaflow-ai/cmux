public import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Pure pointer-event gating policy for immersive onboarding.
///
/// Blocks right-clicks, Control-clicks (macOS synthetic right-click), middle/side-button clicks,
/// and unintended modifier-clicks on the featured app window and onboarding stage surfaces while
/// keeping required onboarding interactions (stage buttons, Beat 2 omnibar/suggestions, Beat 4
/// workspace clicking, auxiliary dialogs/panels, and secondary user windows) working.
@MainActor
enum OnboardingPointerPolicy {
    enum Target: Equatable {
        case featuredAppWindow
        case featuredChildWindow
        case stageWindow(allowContextMenu: Bool)
        case unrelatedWindow
    }

    static func isContextOrAuxButtonEvent(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    static func isLeftMouseEvent(_ type: NSEvent.EventType) -> Bool {
        type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged
    }

    static func isControlClick(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        isLeftMouseEvent(type) && modifiers.contains(.control)
    }

    /// True when a left-mouse event on `featuredAppWindow` (or its child window) carries modifiers
    /// that trigger unintended adjacent actions (Control = context menu, Command = multi-select or
    /// open-in-new-tab, Option = PaneSwapDrag or alternate open, and Shift outside Beat 2 omnibar
    /// text selection). Caps Lock and Fn are ignored so Beat 4 workspace clicking still works.
    static func isForbiddenFeaturedModifierClick(
        type: NSEvent.EventType,
        modifiers: NSEvent.ModifierFlags,
        stage: ImmersiveStage,
        beat: TourBeat,
        nextRequiredShortcutID: String?
    ) -> Bool {
        guard isLeftMouseEvent(type) else { return false }
        let mods = modifiers.intersection([.command, .option, .control, .shift])
        if mods.contains(.control) || mods.contains(.command) || mods.contains(.option) {
            return true
        }
        if mods.contains(.shift) {
            return !(stage == .tour && beat == .shortcuts && nextRequiredShortcutID == "visitWebsite")
        }
        return false
    }

    static func allowsPlainLeftClickOnFeaturedWindow(
        stage: ImmersiveStage,
        beat: TourBeat,
        nextRequiredShortcutID: String?,
        isAnimatingSplashExpansion: Bool,
        isBeat4SpotlightInProgress: Bool = false
    ) -> Bool {
        guard !isAnimatingSplashExpansion, !isBeat4SpotlightInProgress, stage == .tour else { return false }
        switch beat {
        case .shortcuts:
            return nextRequiredShortcutID == "visitWebsite"
        case .jumpBack:
            return true
        case .chat, .browser:
            return false
        }
    }

    static func shouldBlock(
        type: NSEvent.EventType,
        modifiers: NSEvent.ModifierFlags,
        target: Target,
        stage: ImmersiveStage,
        beat: TourBeat,
        nextRequiredShortcutID: String?,
        isAnimatingSplashExpansion: Bool,
        isBeat4SpotlightInProgress: Bool = false
    ) -> Bool {
        switch target {
        case .unrelatedWindow:
            return false
        case .stageWindow(let allowContextMenu):
            if allowContextMenu { return false }
            return isContextOrAuxButtonEvent(type) || isControlClick(type: type, modifiers: modifiers)
        case .featuredAppWindow, .featuredChildWindow:
            if isBeat4SpotlightInProgress && (type == .scrollWheel || isLeftMouseEvent(type)) {
                return true
            }
            if isContextOrAuxButtonEvent(type) || isControlClick(type: type, modifiers: modifiers) {
                return true
            }
            if isForbiddenFeaturedModifierClick(
                type: type,
                modifiers: modifiers,
                stage: stage,
                beat: beat,
                nextRequiredShortcutID: nextRequiredShortcutID
            ) {
                return true
            }
            if isLeftMouseEvent(type) {
                return !allowsPlainLeftClickOnFeaturedWindow(
                    stage: stage,
                    beat: beat,
                    nextRequiredShortcutID: nextRequiredShortcutID,
                    isAnimatingSplashExpansion: isAnimatingSplashExpansion,
                    isBeat4SpotlightInProgress: isBeat4SpotlightInProgress
                )
            }
            return false
        }
    }
}

extension ImmersiveWindowLockCoordinator {
    func blocksMouseEvent(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let c = controller,
              c.isPresented,
              !c.isLanguageMenuOpen,
              c.handoff.isIdle,
              !hasOpenAuxiliaryPanelOrDialog() else { return false }
        let target = classifyPointerTarget(window, controller: c)
        if OnboardingPointerPolicy.shouldBlock(
            type: event.type,
            modifiers: event.modifierFlags,
            target: target,
            stage: c.state.stage,
            beat: c.state.tourBeat,
            nextRequiredShortcutID: c.state.nextRequiredShortcutID,
            isAnimatingSplashExpansion: c.isAnimatingSplashExpansion,
            isBeat4SpotlightInProgress: c.isBeat4SpotlightInProgress
        ) {
            return true
        }
        if target == .featuredAppWindow, event.type == .leftMouseDown,
           isProtectedWindowChromeHit(event.locationInWindow, in: window) {
            return true
        }
        return false
    }

    func handlePointerEvent(_ event: NSEvent) -> NSEvent? {
        guard let c = controller,
              c.isPresented,
              !c.isLanguageMenuOpen,
              c.handoff.isIdle,
              !hasOpenAuxiliaryPanelOrDialog() else {
            controller?.theater.clearDragState()
            return event
        }
        if event.type == .leftMouseDragged {
            if c.theater.handleStageMouseDragged(controller: c) {
                return nil
            }
        } else if event.type == .leftMouseUp {
            let wasDragging = c.theater.isDragging
            c.theater.handleStageMouseUp(controller: c)
            if wasDragging { return nil }
        }
        guard let win = event.window else { return event }
        if blocksMouseEvent(event, in: win) {
            if event.type == .leftMouseDown, c.state.stage == .tour, c.state.isReadyToContinueTour,
               !c.isBeat4SpotlightInProgress, win === c.featuredAppWindow {
                c.handleContinueAttentionClick()
            }
            return nil
        }
        if event.type == .scrollWheel { return event }
        if event.type == .leftMouseDown {
            if win is ImmersiveStageWindow, c.isLockingWindow(win), !c.canRestoreTourFocus {
                let target = c.overlayWindow?.acceptsKey == true ? c.overlayWindow : c.featuredAppWindow
                FocusRoute(.person, "return to the tour").makeKey(target ?? c.backdropWindow)
            }
            c.theater.noteStageMouseDown(event, in: win, controller: c)
            if win === c.featuredAppWindow {
                MainDelivery().run { [weak c] in
                    guard let c else { return }
                    c.theater.restackChildren(controller: c)
                }
            }
        }
        // Left-click outside the HUD controls when a Tour beat is ready to Continue:
        // give the Continue / Next button a minimal attention hop without blocking app interaction.
        if event.type == .leftMouseDown, c.state.stage == .tour, c.state.isReadyToContinueTour,
           !c.isBeat4SpotlightInProgress {
            if win === c.backdropWindow
                || win === c.clickBlockerWindow
                || win === c.sidebarHeaderBlockerWindow
                || win === c.sidebarBottomBlockerWindow
                || win === c.featuredAppWindow {
                c.handleContinueAttentionClick()
            }
        }
        return event
    }

    private func classifyPointerTarget(_ window: NSWindow, controller c: ImmersiveOnboardingController) -> OnboardingPointerPolicy.Target {
        if let appWindow = c.featuredAppWindow {
            if window === appWindow { return .featuredAppWindow }
            if window.parent === appWindow { return .featuredChildWindow }
        }
        if window === c.overlayWindow {
            let allowContextMenu = (c.state.stage == .agents && c.state.isAgentsInlineSignInActive)
            return .stageWindow(allowContextMenu: allowContextMenu)
        }
        if window === c.calculatorDemoWindow || c.allStageWindows.contains(where: { $0 === window }) {
            return .stageWindow(allowContextMenu: false)
        }
        return .unrelatedWindow
    }

    private func isProtectedWindowChromeHit(_ loc: NSPoint, in appWindow: NSWindow) -> Bool {
        let bounds = NSRect(origin: .zero, size: appWindow.frame.size)
        // Swallow outer border clicks (6pt) so users cannot grab edges to resize `featuredAppWindow`.
        let edgeMargin: CGFloat = 6
        if loc.x <= edgeMargin
            || loc.x >= bounds.width - edgeMargin
            || loc.y <= edgeMargin
            || loc.y >= bounds.height - edgeMargin {
            return true
        }
        // Swallow clicks on the three traffic lights (close / minimize / zoom) while keeping
        // them enabled so macOS renders their vivid red/yellow/green colors.
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = appWindow.standardWindowButton(kind) {
                let btnRect = btn.convert(btn.bounds, to: nil)
                if btnRect.insetBy(dx: -3, dy: -3).contains(loc) {
                    return true
                }
            }
        }
        return false
    }
}
