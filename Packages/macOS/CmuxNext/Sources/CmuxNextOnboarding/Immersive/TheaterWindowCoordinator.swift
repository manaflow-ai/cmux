import AppKit
import CmuxNextDesign
import CmuxNextPages
import QuartzCore

public enum TheaterWindowCommand: Sendable {
    case minimize
    case armDrag
}

/// Coordinates the chromeless rounded obsidian Theater Window (`backdropWindow`):
/// - Normal-level child-window stacking so Menu Bar, Dock, Keychain, Finder, System Settings, and
///   other apps behave naturally while onboarding's internal Z-order stays strictly intact.
/// - Synchronized 120Hz dragging from any empty obsidian area across every stage (including live
///   `SLSSetWindowTransform` tracking during Splash).
/// - Clean Dock minimization and restoration via the Theater Window's yellow traffic light.
@MainActor
final class TheaterWindowCoordinator {
    var customOrigin: NSPoint?
    var layoutVisibleFrame: NSRect?

    private var dragArmed = false
    private(set) var isDragging = false
    private weak var dragAnchorWindow: NSWindow?
    private var dragAnchorMouseScreen: NSPoint = .zero
    private var dragAnchorBackdropOrigin: NSPoint = .zero

    func reset() {
        customOrigin = nil
        layoutVisibleFrame = nil
        clearDragState()
    }

    func clearDragState() {
        dragArmed = false
        isDragging = false
        dragAnchorWindow = nil
    }

    func currentStageFrame(for screen: NSScreen?, fallback: NSRect? = nil) -> NSRect {
        let visible = screen?.visibleFrame ?? screen?.frame ?? fallback ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return SplashStageGeometry.stageMetrics(visibleFrame: visible, originOverride: customOrigin).stageFrame
    }

    func attachChild(_ child: NSWindow, to backdrop: ImmersiveStageWindow, above anchor: NSWindow? = nil) {
        guard child !== backdrop else { return }
        if child.level != .normal { child.level = .normal }
        if child.parent !== backdrop {
            child.parent?.removeChildWindow(child)
            backdrop.addChildWindow(child, ordered: .above)
        }
        let target = anchor ?? backdrop
        if target.windowNumber > 0 {
            child.order(.above, relativeTo: target.windowNumber)
        }
    }

    func detachChild(_ child: NSWindow?) {
        guard let child, let parent = child.parent else { return }
        parent.removeChildWindow(child)
    }

    func prepareAppWindowForHandoff(_ appWindow: NSWindow) {
        detachChild(appWindow)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            appWindow.standardWindowButton(kind)?.isHidden = false
            appWindow.standardWindowButton(kind)?.isEnabled = true
        }
    }

    func detachAllChildren(from backdrop: ImmersiveStageWindow?) {
        guard let backdrop else { return }
        for child in backdrop.childWindows ?? [] {
            backdrop.removeChildWindow(child)
        }
    }

    /// Re-establishes strict bottom-to-top stacking of all visible Theater Window children at
    /// standard `.normal` level without ever stealing focus or jumping over other apps.
    func restackChildren(controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow, backdrop.isVisible, !backdrop.isMiniaturized else { return }
        if backdrop.level != .normal { backdrop.level = .normal }

        let showsApp = c.state.stage == .splash || c.state.stage == .tour || c.state.stage == .personalize
        var desired: [NSWindow] = []

        if c.isAnimatingSplashExpansion {
            if let overlay = c.overlayWindow, overlay.isVisible { desired.append(overlay) }
            if let appWindow = c.featuredAppWindow, c.handoff.isIdle { desired.append(appWindow) }
            for win in ([c.clickBlockerWindow, c.tourTopWindow, c.tourBottomWindow] as [NSWindow?]).compactMap(\.self) where win.isVisible {
                desired.append(win)
            }
        } else {
            if showsApp, let appWindow = c.featuredAppWindow, c.handoff.isIdle {
                desired.append(appWindow)
            } else if let appWindow = c.featuredAppWindow, appWindow.parent === backdrop {
                detachChild(appWindow)
                if c.handoff.isIdle, backdrop.windowNumber > 0 {
                    appWindow.order(.below, relativeTo: backdrop.windowNumber)
                }
            }

            let shields: [NSWindow?] = [c.inputShieldWindow, c.clickBlockerWindow, c.sidebarHeaderBlockerWindow, c.sidebarBottomBlockerWindow]
            for win in shields.compactMap(\.self) where win.isVisible { desired.append(win) }

            let huds: [NSWindow?] = [c.tourTopWindow, c.tourBottomWindow, c.coachmarkWindow, c.calculatorDemoWindow]
            for win in huds.compactMap(\.self) where win.isVisible { desired.append(win) }

            if let overlay = c.overlayWindow, overlay.isVisible { desired.append(overlay) }
        }

        enforceChildAttachmentOrder(desired, on: backdrop)
    }

    /// Guarantees AppKit's `backdrop.childWindows` order matches `desired` bottom-to-top.
    /// In AppKit, `order(.above, relativeTo:)` alone cannot override sibling `childWindows` order
    /// when a lower window (e.g. `featuredAppWindow` entering Personalize) attaches after an
    /// already-attached higher window (`overlayWindow`). Re-attaching from the first out-of-order
    /// window fixes both AppKit's child list and WindowServer's compositor stacking in one pass.
    func enforceChildAttachmentOrder(_ desired: [NSWindow], on backdrop: NSWindow) {
        let existing = backdrop.childWindows ?? []
        let desiredIDs = desired.map(ObjectIdentifier.init)
        let relevantExisting = existing.filter { desiredIDs.contains(ObjectIdentifier($0)) }

        var prefixMatched = 0
        while prefixMatched < desired.count,
              prefixMatched < relevantExisting.count,
              relevantExisting[prefixMatched] === desired[prefixMatched] {
            prefixMatched += 1
        }

        if prefixMatched < desired.count {
            for win in desired[prefixMatched...] where win.parent === backdrop {
                backdrop.removeChildWindow(win)
            }
        }

        var anchor: NSWindow = backdrop
        for (idx, win) in desired.enumerated() where win !== backdrop {
            if win.level != .normal { win.level = .normal }
            if idx >= prefixMatched || win.parent !== backdrop {
                if win.parent !== nil, win.parent !== backdrop {
                    win.parent?.removeChildWindow(win)
                }
                backdrop.addChildWindow(win, ordered: .above)
            }
            if anchor.windowNumber > 0 {
                win.order(.above, relativeTo: anchor.windowNumber)
            }
            anchor = topMostWindow(in: win)
        }
    }

    private func topMostWindow(in root: NSWindow) -> NSWindow {
        var descendants: [NSWindow] = []
        var visited = Set<ObjectIdentifier>()
        func collect(_ win: NSWindow) {
            guard visited.insert(ObjectIdentifier(win)).inserted else { return }
            descendants.append(win)
            for child in win.childWindows ?? [] where child.isVisible {
                collect(child)
            }
        }
        collect(root)
        let ordered = NSApp.orderedWindows
        return descendants.min { lhs, rhs in
            let li = ordered.firstIndex { $0 === lhs } ?? Int.max
            let ri = ordered.firstIndex { $0 === rhs } ?? Int.max
            return li < ri
        } ?? root
    }

    // MARK: - Synchronized Theater Window Dragging

    func noteStageMouseDown(_ event: NSEvent, in window: NSWindow, controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow, !backdrop.isMiniaturized, !c.isAnimatingSplashExpansion else {
            clearDragState()
            return
        }
        guard window === backdrop || window === c.overlayWindow || window === c.tourTopWindow || window === c.tourBottomWindow else {
            clearDragState()
            return
        }
        dragAnchorWindow = window
        dragAnchorMouseScreen = NSEvent.mouseLocation
        dragAnchorBackdropOrigin = backdrop.frame.origin
        isDragging = false
        // Arm drag synchronously on empty backdrop margins AND across the entire top titlebar drag strip
        // (leaving the left traffic lights and right mute/skip buttons clickable with zero drag interference).
        let topOffset = backdrop.frame.maxY - dragAnchorMouseScreen.y
        let leftOffset = dragAnchorMouseScreen.x - backdrop.frame.minX
        let rightOffset = backdrop.frame.maxX - dragAnchorMouseScreen.x
        let inTopDragStrip = topOffset >= 0 && topOffset <= 54 && leftOffset > 96 && rightOffset > 160
        dragArmed = (window === backdrop) || inTopDragStrip
    }

    func armDragFromWebView() {
        guard (NSEvent.pressedMouseButtons & 1) != 0, dragAnchorWindow != nil else { return }
        dragArmed = true
    }

    func handleStageMouseDragged(controller c: ImmersiveOnboardingController) -> Bool {
        guard dragArmed, c.isPresented, let backdrop = c.backdropWindow, !backdrop.isMiniaturized, !c.isAnimatingSplashExpansion else {
            return false
        }
        let mouse = NSEvent.mouseLocation
        let rawDX = mouse.x - dragAnchorMouseScreen.x
        let rawDY = mouse.y - dragAnchorMouseScreen.y
        if !isDragging {
            guard hypot(rawDX, rawDY) >= 3.5 else { return false }
            isDragging = true
        }
        let proposed = NSPoint(x: dragAnchorBackdropOrigin.x + rawDX, y: dragAnchorBackdropOrigin.y + rawDY)
        let targetScreen = screenForDraggedTheater(mouse: mouse, fallback: backdrop.screen ?? c.resolveLockedStageScreen())
        let visible = targetScreen?.visibleFrame ?? targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let clamped = SplashStageGeometry.clampedTheaterOrigin(proposed, size: backdrop.frame.size, visibleFrame: visible)
        translateTheater(to: clamped, controller: c)
        return true
    }

    func handleStageMouseUp(controller c: ImmersiveOnboardingController) {
        let wasDragging = isDragging
        clearDragState()
        guard wasDragging, let backdrop = c.backdropWindow else { return }
        if let screen = backdrop.screen, screen !== c.lockedStageScreen {
            c.lockedStageScreen = screen
            c.lockedStageScreenFrame = screen.frame
            c.lockedStageScreenScale = screen.backingScaleFactor
            c.savedDesktopVisibleFrame = screen.visibleFrame
            // Fit the destination once the drag ends. Resizing under the pointer
            // would move the title bar away from the drag anchor.
            let target = SplashStageGeometry.theaterWindowFrame(in: screen.visibleFrame)
            if target.size != backdrop.frame.size {
                customOrigin = nil
                c.applyWindowLayout(stage: c.state.stage, beat: c.state.tourBeat)
                if c.state.stage == .splash { c.reapplySplashOpticalScale() }
            } else {
                layoutVisibleFrame = screen.visibleFrame
            }
        }
    }

    func handleExternalTheaterMove(controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow, !backdrop.isMiniaturized else { return }
        let oldOrigin = backdrop.lockedFrame.origin
        let newOrigin = backdrop.frame.origin
        let dx = newOrigin.x - oldOrigin.x
        let dy = newOrigin.y - oldOrigin.y
        // AppKit can deliver didMove after a programmatic layout has finished.
        guard abs(dx) >= 0.5 || abs(dy) >= 0.5 else { return }
        customOrigin = newOrigin
        backdrop.syncLockedOriginWithoutMove(newOrigin)
        syncChildrenAfterTranslation(dx: dx, dy: dy, backdrop: backdrop, controller: c)
    }

    private func translateTheater(to newOrigin: NSPoint, controller c: ImmersiveOnboardingController) {
        guard let backdrop = c.backdropWindow else { return }
        let oldOrigin = backdrop.frame.origin
        let dx = newOrigin.x - oldOrigin.x
        let dy = newOrigin.y - oldOrigin.y
        guard abs(dx) >= 0.5 || abs(dy) >= 0.5 else { return }

        customOrigin = newOrigin
        c.programmaticAppWindowFrameDepth += 1
        defer { c.programmaticAppWindowFrameDepth = max(0, c.programmaticAppWindowFrameDepth - 1) }

        backdrop.setLockedFrame(NSRect(origin: newOrigin, size: backdrop.frame.size), display: false)
        syncChildrenAfterTranslation(dx: dx, dy: dy, backdrop: backdrop, controller: c)
    }

    private func syncChildrenAfterTranslation(dx: CGFloat, dy: CGFloat, backdrop: ImmersiveStageWindow, controller c: ImmersiveOnboardingController) {
        c.programmaticAppWindowFrameDepth += 1
        defer { c.programmaticAppWindowFrameDepth = max(0, c.programmaticAppWindowFrameDepth - 1) }

        let childStageWindows = c.allStageWindows.filter { $0 !== backdrop }
            + ([c.calculatorDemoWindow as? ImmersiveStageWindow]).compactMap(\.self)
        for win in childStageWindows {
            win.shiftLockedFrame(dx: dx, dy: dy, moveWindowIfDetached: win.parent !== backdrop)
        }
        if let appLocked = c.lockedAppWindowFrame {
            let shifted = NSRect(x: appLocked.minX + dx, y: appLocked.minY + dy, width: appLocked.width, height: appLocked.height)
            c.lockedAppWindowFrame = shifted
            if let appWindow = c.featuredAppWindow, appWindow.parent !== backdrop {
                appWindow.setFrame(shifted, display: false)
            }
        }
        c.shiftCachedCoachmarkFrame(dx: dx, dy: dy)
        if c.state.stage == .splash, !c.isAnimatingSplashExpansion, let appWindow = c.featuredAppWindow {
            let splashRect = SplashStageGeometry.stageMetrics(stageFrame: backdrop.frame).splashWindowAppKitRect
            c.opticalScaler.applyTracked(window: appWindow, visualRect: splashRect, alpha: c.splashWindowRevealedAlpha)
        }
    }

    private func screenForDraggedTheater(mouse: NSPoint, fallback: NSScreen?) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(mouse) } ?? fallback ?? OnboardingScreen.preferred()
    }

    // MARK: - Minimize & Deminiaturize

    func minimizeTheater(controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow, !backdrop.isMiniaturized else { return }
        clearDragState()
        backdrop.performTheaterMiniaturize()
    }

    func deminiaturizeIfNeeded(controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow else { return }
        if backdrop.isMiniaturized {
            backdrop.deminiaturize(nil)
        }
        handleTheaterDeminiaturized(controller: c)
    }

    func handleTheaterDeminiaturized(controller c: ImmersiveOnboardingController) {
        guard c.isPresented, let backdrop = c.backdropWindow, !backdrop.isMiniaturized else { return }
        restackChildren(controller: c)
        if c.state.stage == .splash {
            c.reapplySplashOpticalScale()
        }
        if let content = c.featuredAppWindow?.contentView, c.featuredAppWindow?.isVisible == true {
            PageWebView.syncChromiumVisibility(in: content)
        }
    }
}
