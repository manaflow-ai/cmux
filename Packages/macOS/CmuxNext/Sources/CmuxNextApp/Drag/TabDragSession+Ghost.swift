import AppKit
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextTabs
import QuartzCore

// Ghost presentation, the frame clock, and how a drag lands.
extension TabDragSession {
    // MARK: Ghost

    func present(_ drag: Drag) {
        let source = drag.source
        let tabSize = source.screenFrame.size
        let presentation: Presentation
        let rect: CGRect
        var scale: CGFloat = 1
        if let slot = drag.winner?.proposal.ghostFrame {
            presentation = .inline(slot)
            rect = TabDragGeometry.inlineRect(pointer: drag.point, grabOffset: source.grabOffset, tabSize: tabSize, slot: slot, strip: drag.winner?.proposal.ghostSpan)
        } else {
            presentation = .card
            rect = TabDragGeometry.floatingRect(pointer: drag.point, grabOffset: source.grabOffset, tabSize: tabSize)
            if drag.winner != nil || drag.workspaceHighlight != nil { scale = DragTunables.ghostTargetScale.value }
        }
        let jump = presentation != drag.presentation
        drag.presentation = presentation
        let cardness: CGFloat = if case .inline = presentation { 0 } else { 1 }
        drag.motion.setTarget(rect, cardness: cardness, scale: scale, jump: jump)
        drag.ghost.render(drag.motion)
    }

    func wake(_ drag: Drag) {
        drag.link?.activate()
    }

    /// One ghost frame; false once the ghost settled.
    func tick(_ current: Drag, elapsed dt: Double) -> Bool { // perf-hot: 2ms drag-frame (every frame of a drag)
        guard current === drag || current === landing else { return false }
        var moving = current.motion.step(dt)
        if current === drag, autoscroll(current, dt: dt) {
            update(current.point)
            moving = true
        }
        // A pointer resting on a pane edge or a sidebar slot sends no events: hit-test again once it arms.
        if current === drag, let deadline = (current.winner?.provider as? LayoutTabDropTarget)?.dwellDeadline
            ?? (current.winner?.provider as? SidebarTabDropTarget)?.dwellDeadline {
            if CACurrentMediaTime() >= deadline { update(current.point) }
            moving = true
        }
        current.ghost.render(current.motion)
        guard !moving, !(current === landing && current.ghost.awaitsStrip(ended: current.lifecycle.isEnded)) else { return true }
        if current === landing { finishLanding() }
        return false
    }

    /// The ghost's panel went out of sight (FrameScheduler+Sight): a landing ghost lands now and its
    /// landing finishes; a live drag's ghost takes its target (the next pointer event wakes it again).
    func settleGhost(_ current: Drag) {
        guard current === drag || current === landing else { return }
        current.motion.snap()
        current.ghost.render(current.motion)
        if current === landing { finishLanding() }
    }

    /// Auto-scrolls the columns screen under the pointer. Strips and the
    /// sidebar auto-scroll themselves while they hold a drag.
    func autoscroll(_ drag: Drag, dt: Double) -> Bool {
        guard let controller = window(at: drag.point), let layout = controller.content(atScreen: drag.point)?.layoutView, let window = layout.window else {
            return false
        }
        return layout.autoscrollTabDrag(locationInWindow: window.convertPoint(fromScreen: drag.point), dt: dt)
    }

    // MARK: Finish

    /// Ends the drag: commits the current outcome, or cancels with a spring
    /// back. Every path ends the lifecycle.
    func finish(commit: Bool) {
        guard let drag else { return }
        self.drag = nil
        removeMonitors(drag)
        if case .workspaces = drag.source.item { return finishWorkspaces(drag, commit: commit) }
        let outcome = commit ? drag.outcome : .cancel
        if commit { noteCommit(drag) }
        focusDragEnded(drag, outcome: outcome)
        let winner = drag.winner
        for provider in drag.touched.values where provider !== winner?.provider || outcome == .cancel {
            provider.dropEnded(committed: nil)
        }
        // A strip slot's outline lives in a layout that may not have answered.
        drag.outlinedLayout?.dropExited()
        drag.outlinedLayout = nil
        switch outcome {
        case .cancel:
            drag.lifecycle.cancel()
            land(drag, at: drag.source.screenFrame, cardness: 0, opacity: 1, scale: 1)
        case .moveWindow(let point):
            drag.lifecycle.cancel()
            if let window = drag.source.window?.window {
                window.setFrame(tearOffFrame(drag, at: point, size: window.frame.size), display: true)
            }
            land(drag, at: drag.source.screenFrame, cardness: 0, opacity: 0, scale: 1)
        case .moveWorkspaceToNewWindow, .moveWorkspace:
            // The tabs stay in their workspace; the workspace itself moves.
            // Its winning sidebar still owns a gap, even when the workspace stays in its current slot.
            winner?.provider.dropEnded(committed: winner?.proposal)
            drag.lifecycle.cancel()
            moveSourceWorkspace(outcome, drag: drag)
            land(drag, at: drag.source.screenFrame, cardness: 0, opacity: 0, scale: 1)
        default:
            let hand = TabDropHandOver(drag.source.payload, on: winner?.provider, slot: winner?.proposal.ghostFrame, outcome: outcome, ghost: drag.ghost, motion: drag.motion)
            drag.settleDrop = if let hand { hand.begin(winner?.proposal) } else { winner?.provider.dropEnded(committed: winner?.proposal) }
            guard let transaction = drag.lifecycle.beginCommit() else { return land(drag, at: drag.motion.targetRect, cardness: 0, opacity: 0, scale: 1) }
            execute(outcome, drag: drag, transaction: transaction)
            if let hand, let opacity = hand.take(drag.ghost, sync: { if let left = drag.source.pane, left.stripModel.stripID != hand.stripID, !left.pane.tabs.isEmpty { left.syncStripFromStore() }; paneController(stripID: hand.stripID)?.syncStripFromStore() }) { return land(drag, at: hand.card, cardness: 0, opacity: opacity, scale: 1) } // the pane the tab left first: it shows its next tab in this turn, else the new pane's show waits behind it for display frames (`canTakeContent`); not a pane left with no tab (the move's own close)
            if let slot = winner?.proposal.ghostFrame {
                land(drag, at: slot, cardness: 0, opacity: 1, scale: 1)
            } else {
                land(drag, at: TabDragGeometry.centered(drag.motion.targetRect, on: winner?.proposal.highlightFrame),
                     cardness: 1, opacity: 0, scale: DragTunables.ghostLandScale.value)
            }
        }
    }

    /// A drop where nothing answered inside a window is a resolver defect and says so instead of springing back
    /// silently (tab-dnd); a refused zone springs back without a word (Lawrence 2026-10-05). A drop into a workspace
    /// shown beside the focused one (`sidebar.multiView`) focuses it first, unless Option files the tabs away.
    func noteCommit(_ drag: Drag) {
        guard case .none = drag.resolution.preview else { return drag.filesAway ? () : drag.winner?.window?.focusDropTarget(drag.outcome, atScreen: drag.point) ?? () }
        services.registry.refuse(drag.noTargetReason ?? TabDropStrings.noTarget)
    }

    /// Animates the ghost to its landing and closes it when it settles.
    func land(_ drag: Drag, at rect: CGRect, cardness: CGFloat, opacity: CGFloat, scale: CGFloat) {
        finishLanding()
        // The release lands on the settle spring; its velocity cannot take the ghost past its landing (`TabDragGhostMotion.step`).
        drag.motion.rectSpring = Motion.tabs.spring(.settle)
        drag.motion.setTarget(rect, cardness: cardness, opacity: opacity, scale: scale, jump: true,
                              velocity: drag.releaseVelocity(at: CACurrentMediaTime()))
        landing = drag
        if drag.motion.reduceMotion {
            finishLanding()
            return
        }
        drag.ghost.render(drag.motion)
        wake(drag)
    }

    func finishLanding() {
        guard let landing else { return }
        self.landing = nil
        end(landing)
    }

    func end(_ drag: Drag) {
        removeMonitors(drag)
        drag.link?.deactivate()
        drag.link = nil
        drag.ghost.close()
    }

    func removeMonitors(_ drag: Drag) {
        if let monitor = drag.monitor { NSEvent.removeMonitor(monitor) }
        drag.monitor = nil
        resignObserver = nil
    }

    func tearOffFrame(_ drag: Drag, at point: CGPoint, size: CGSize) -> CGRect {
        let visible = NSScreen.screens.first { $0.frame.contains(point) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let windowSize = size == .zero ? CGSize(width: 1100, height: 720) : size
        return TabDragGeometry.tearOffFrame(pointer: point, grabOffset: drag.source.grabOffset, tabSize: drag.source.screenFrame.size,
                                            tabOffset: drag.source.tabOffset, windowSize: windowSize, visible: visible)
    }
}
