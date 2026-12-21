public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
public import CoreGraphics
import GhosttyNextKit
import IOSurface

/// Explicit presentation lifecycle phase of a `TerminalSurfaceView`, replacing implicit boolean flags
/// across detach, hide/park, reveal preparation, and live frame commits.
@MainActor
public enum SurfacePresentationPhase: Equatable, Sendable {
    /// Surface has never been shown in a window or has been torn down.
    case detached
    /// Surface is hidden or parked; `lastCommittedSize` records the size of its last committed frame.
    case parked(lastCommittedSize: CGSize, pendingForcedReport: Bool, resendsGrid: Bool)
    /// Surface is preparing to show at `targetSize`/`scale` (either purged or resized since last commit).
    case preparing(targetSize: CGSize, scale: CGFloat, generation: UInt64, purged: Bool)
    /// Surface is visible and showing a frame committed at `committedSize` and `generation`.
    case live(committedSize: CGSize, generation: UInt64)
}

/// Top-level presentation state tracker owned by `TerminalSurfaceView` (kept as a value type outside
/// `extension TerminalSurfaceView` so presentation logic stays modular and pure).
@MainActor
struct TerminalPresentationTracker {
    private(set) var phase: SurfacePresentationPhase = .detached
    /// Explicit target backing scale passed at init or `prepareForReveal`, avoiding `NSScreen.main`.
    var explicitBackingScale: CGFloat?
    /// True once initialized with valid non-zero bounds or laid out / prepared at non-zero target bounds.
    var hasValidLayout = false
    /// Size of the last frame committed while shown (`.zero` before first committed shown frame).
    private(set) var lastCommittedSize: CGSize = .zero
    /// Backing scale of the last frame committed while shown (`0` before first committed shown frame).
    private(set) var lastCommittedScale: CGFloat = 0
    /// True when the current reveal had a size or scale change relative to `lastCommittedSize`/`lastCommittedScale`.
    private(set) var isSizeChangedReveal = false
    /// True when the current reveal found a purged volatile IOSurface.
    private(set) var isPurgedReveal = false
    /// Present counter snapshot when waiting for a same-size purged-IOSurface refresh; nil otherwise.
    private(set) var purgedWaitPresentCount: UInt64?
    /// Diagnostic order log for reveal sequencing tests (`occlusion` before `scale`/`size`/`present`).
    var revealSequence: [String] = []

    var isPreparing: Bool {
        if case .preparing = phase { return true }
        return false
    }

    mutating func noteValidLayout() {
        hasValidLayout = true
    }

    mutating func willPrepare(targetRect: CGRect, scale: CGFloat) {
        if scale > 0 { explicitBackingScale = scale }
        if targetRect.width >= 1, targetRect.height >= 1 { hasValidLayout = true }
    }

    mutating func didHide(pendingForcedReport: Bool, resendsGrid: Bool) {
        isSizeChangedReveal = false
        isPurgedReveal = false
        purgedWaitPresentCount = nil
        phase = .parked(lastCommittedSize: lastCommittedSize, pendingForcedReport: pendingForcedReport, resendsGrid: resendsGrid)
    }

    mutating func didDetach() {
        isSizeChangedReveal = false
        isPurgedReveal = false
        purgedWaitPresentCount = nil
        phase = .detached
    }

    mutating func consumeSizeChangedReveal() {
        isSizeChangedReveal = false
    }

    mutating func beginPurgedRefreshWait(presentCount: UInt64) {
        purgedWaitPresentCount = presentCount
        isPurgedReveal = true
    }

    func awaitsPurgedRefresh(currentPresentCount: UInt64) -> Bool {
        guard let baseline = purgedWaitPresentCount else { return false }
        return currentPresentCount <= baseline
    }

    mutating func clearPurgedRefreshWait() {
        purgedWaitPresentCount = nil
        isPurgedReveal = false
    }

    /// Evaluates whether revealing at `(targetSize, scale)` requires a fresh frame before swapping in.
    func needsRevealRedraw(for targetSize: CGSize, scale: CGFloat, volatilePurged: Bool = false) -> Bool {
        if volatilePurged || isPurgedReveal { return true }
        guard lastCommittedSize.width >= 1, lastCommittedSize.height >= 1 else { return false }
        let sizeMismatch = targetSize.width >= 1 && targetSize.height >= 1
            && (abs(lastCommittedSize.width - targetSize.width) > 0.5 || abs(lastCommittedSize.height - targetSize.height) > 0.5)
        let scaleMismatch = lastCommittedScale > 0 && scale > 0 && abs(lastCommittedScale - scale) > 0.01
        return sizeMismatch || scaleMismatch
    }

    /// Transitions into `.preparing` or `.live` on reveal. Returns whether this reveal needs a pre-commit frame.
    @discardableResult
    mutating func beginReveal(targetSize: CGSize, scale: CGFloat, generation: UInt64, purged: Bool) -> Bool {
        if targetSize.width >= 1, targetSize.height >= 1 { hasValidLayout = true }
        let sizeMismatch = lastCommittedSize.width >= 1 && lastCommittedSize.height >= 1
            && targetSize.width >= 1 && targetSize.height >= 1
            && (abs(lastCommittedSize.width - targetSize.width) > 0.5 || abs(lastCommittedSize.height - targetSize.height) > 0.5)
        let scaleMismatch = lastCommittedScale > 0 && scale > 0 && abs(lastCommittedScale - scale) > 0.01
        isSizeChangedReveal = sizeMismatch || scaleMismatch
        isPurgedReveal = purged
        if isSizeChangedReveal || purged {
            phase = .preparing(targetSize: targetSize, scale: scale, generation: generation, purged: purged)
            return true
        }
        let committed = targetSize.width >= 1 && targetSize.height >= 1 ? targetSize : lastCommittedSize
        if committed.width >= 1, committed.height >= 1 { lastCommittedSize = committed }
        if scale > 0 { lastCommittedScale = scale }
        phase = .live(committedSize: lastCommittedSize, generation: generation)
        return false
    }

    mutating func didCommitFrame(size: CGSize, scale: CGFloat, generation: UInt64) {
        if size.width >= 1, size.height >= 1 {
            hasValidLayout = true
            lastCommittedSize = size
        }
        if scale > 0 { lastCommittedScale = scale }
        isSizeChangedReveal = false
        isPurgedReveal = false
        purgedWaitPresentCount = nil
        phase = .live(committedSize: lastCommittedSize, generation: generation)
    }
}

/// Top-level reveal & teardown coordinator for `TerminalSurfaceView` (kept outside `extension TerminalSurfaceView`
/// so presentation transitions stay modular and `TerminalSurfaceView` stays compact).
@MainActor
enum TerminalSurfaceReveal {
    static func tearDown(_ view: TerminalSurfaceView) {
        view.observeWindow(false)
        TerminalSecureInput.release(view)
        view.cancelGridReport()
        view.dropAheadForHide()
        view.linkPointer.exited()
        view.framePresenter?.cancel(view)
        view.flushRevealRedraws()
        view.presentation.didDetach()
        view.volatileFrame = nil
        view.clearSurfaceHandles()
        view.teardownSlot.drainOnMain()
    }

    static func prepare(_ view: TerminalSurfaceView, targetRect: CGRect, scale: CGFloat) {
        view.presentation.willPrepare(targetRect: targetRect, scale: scale)
        guard targetRect.width >= 1, targetRect.height >= 1 else { return }
        if view.frame != targetRect {
            // A surface still shown (its pane revealed again before it parked) reports this size at once; it is the
            // prediction, so it waits for the reveal's layout (feedback reveal-resize-bounce).
            view.gridReports.preparesReveal = true
            view.frame = targetRect
            view.gridReports.preparesReveal = false
        }
        view.frameOwnership.wanted = targetRect
        view.frameOwnership.ahead = nil
        view.frameOwnership.pendingAhead = nil
    }

    static func isVolatilePurged(_ view: TerminalSurfaceView) -> Bool {
        view.volatileFrame?.isPurged ?? false
    }

    /// Runs reveal sequencing in strict order:
    /// 1. reclaim `volatileFrame` (falling back to `pausedPicture` if purged) + wake `ghostty_surface_set_occlusion`,
    /// 2. apply content scale and target size (preserving `pendingForcedReport` if bounds are still zero),
    /// 3. request pre-commit present on purged or size/scale-changed reveals, refreshing only when no resize queued a frame.
    static func syncWindowState(_ view: TerminalSurfaceView) {
        let shown = view.window != nil && !view.isHiddenOrHasHiddenAncestor && !view.isParkedOrHasParkedAncestor
        view.setShown(shown)
        view.observeWindow(shown)
        if !shown {
            view.linkPointer.exited()
            view.cancelGridReport()
            view.dropAheadForHide()
            if view.window == nil {
                view.presentation.didDetach()
                view.stopFollowingResizeGesture()
            } else {
                view.presentation.didHide(pendingForcedReport: view.pendingForcedReport, resendsGrid: view.resendsShownGrid)
            }
            view.flushRevealRedraws()
            view.updateOcclusion()
            view.updateFocus()
            return
        }
        view.presentation.revealSequence = []
        let (wokeOcclusion, saved) = wakeOcclusion(view)
        if saved == .purged, let picture = view.pausedPicture, let session = view.session, !session.frameHold.isHolding {
            session.frameHold.begin(lastFrame: .image(picture), over: view, in: session.view, deadline: TerminalFrameHold.limit)
        }
        let prevGen = view.frameOwnership.resizeGeneration
        let needsFrame = view.presentation.beginReveal(
            targetSize: view.bounds.size, scale: view.resolvedBackingScale, generation: prevGen, purged: saved == .purged
        )
        view.presentation.revealSequence.append("scale")
        view.updateContentScale()
        if view.pendingForcedReport, view.isInPaneMotion { view.forceNextGridReport() }
        let joined = view.isInPaneMotion && view.joinPaneMotion()
        view.presentation.revealSequence.append("size")
        let sized = view.updateSurfaceSize(
            forceReport: view.pendingForcedReport && !joined, justShown: true,
            revealResized: !joined && view.presentation.isSizeChangedReveal
        )
        if sized {
            view.pendingForcedReport = false
            view.presentation.consumeSizeChangedReveal()
        }
        if joined { view.resendsShownGrid = false } else if sized { view.resendShownGrid(atRest: !view.isInPaneMotion && !view.isFollowingResizeGesture) }
        let resizeQueuedFrame = view.frameOwnership.resizeGeneration != prevGen
        let purgedSameSize = saved == .purged && !resizeQueuedFrame
        view.presentation.revealSequence.append("present")
        if resizeQueuedFrame || (needsFrame && !purgedSameSize), let presenter = view.framePresenter {
            presenter.request(view)
        } else if purgedSameSize {
            let presents = view.bridge.takeUnretainedValue().presents
            view.presentation.beginPurgedRefreshWait(presentCount: presents.count)
            presents.setOnPresent { [weak view] in
                MainDelivery().later { view?.purgedRefreshFramePresented() }
            }
            if let surface = view.surface { ghostty_surface_refresh(surface) }
            view.framePresenter?.watch(view)
        } else {
            view.requestPresentIfNeeded()
        }
        if wokeOcclusion {
            if !resizeQueuedFrame && !purgedSameSize, let surface = view.surface { ghostty_surface_refresh(surface) }
            if !(needsFrame || resizeQueuedFrame) { view.frameOwnershipDidReveal() }
            view.session?.surfaceRevealed(view, saved: saved)
        }
        view.updateFocus()
    }

    private static func wakeOcclusion(_ view: TerminalSurfaceView) -> (woke: Bool, saved: TerminalRevealReport.SavedFrame) {
        guard let surface = view.surface else { return (false, .none) }
        let inputs = WindowDrawPolicy.inputs(for: view, suspended: view.isRenderingSuspended, forced: view.mirrorDemand > 0)
        view.setPauseState(inputs.pause, inputs: inputs)
        let drawing = inputs.pause == nil
        guard drawing != view.lastOcclusionVisible else {
            let saved = drawing ? view.holdPresentedFrame(volatile: false) : .none
            if drawing { view.presentation.revealSequence.append("occlusion") }
            return (false, saved)
        }
        view.setLastOcclusionVisible(drawing)
        view.session?.frameChanges.wake()
        let saved = view.holdPresentedFrame(volatile: !drawing)
        view.presentation.revealSequence.append("occlusion")
        ghostty_surface_set_occlusion(surface, drawing)
        return (drawing, saved)
    }
}
