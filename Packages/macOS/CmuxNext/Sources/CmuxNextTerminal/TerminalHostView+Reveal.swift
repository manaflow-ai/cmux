public import AppKit
public import CmuxNextDesign

extension TerminalHostView: RevealPreparable {
    var resolvedBackingScale: CGFloat {
        if let scale = window?.backingScaleFactor, scale > 0 { return scale }
        if let scale = explicitBackingScale, scale > 0 { return scale }
        return 2
    }

    /// Computes the surface frame for a host of `hostSize` without mutating layout.
    func targetSurfaceFrame(for hostSize: CGSize) -> CGRect {
        let accessory = bottomAccessory.flatMap { !$0.isHidden ? min(hostSize.height, ceil($0.fittingSize.height)) : 0 } ?? 0
        let width = Self.surfaceWidth(hostWidth: hostSize.width)
        return CGRect(x: 0, y: accessory, width: width, height: max(0, hostSize.height - accessory))
    }

    /// Records the upcoming reveal target size and scale before a paint-hold decision runs so
    /// `awaitsRevealPaint` sees size/scale mismatches before `install` unhides the host.
    public func prepareTargetForHoldCheck(targetRect: CGRect, scale: CGFloat) {
        if scale > 0 { explicitBackingScale = scale }
        pendingRevealTarget = targetRect.width >= 1 && targetRect.height >= 1 ? targetRect.size : nil
    }

    /// Clears the transient reveal target recorded for a paint-hold check once the show finishes.
    public func clearPendingRevealTarget() {
        pendingRevealTarget = nil
    }

    /// Sizes the host and its surface to exact target bounds while hidden so `viewDidUnhide` and
    /// `viewDidMoveToWindow` never run against stale parked or `800x600` bounds.
    public func prepareForReveal(targetRect: CGRect, scale: CGFloat) {
        if scale > 0 { explicitBackingScale = scale }
        pendingRevealTarget = nil
        guard targetRect.width >= 1, targetRect.height >= 1 else { return }
        if frame != targetRect { frame = targetRect }
        let surfaceRect = targetSurfaceFrame(for: targetRect.size)
        current?.prepareForReveal(targetRect: surfaceRect, scale: resolvedBackingScale)
    }

    /// Zero-copy paint gate for `PaneFirstPaintGated`: holds the outgoing tab ONLY when this
    /// terminal's target reveal size/scale differs from its last committed frame, its volatile
    /// frame was purged, or it has shown no frame yet (``TerminalFirstFrame``); `0 ms` when unchanged.
    public var awaitsRevealPaint: Bool {
        guard let current else { return false }
        let hostSize = pendingRevealTarget ?? bounds.size
        let targetSurfaceSize = targetSurfaceFrame(for: hostSize).size
        let scale = resolvedBackingScale
        if current.presentation.needsRevealRedraw(for: targetSurfaceSize, scale: scale, volatilePurged: current.isVolatileFramePurged) {
            return true
        }
        return current.awaitsSizedFrame || current.awaitsPurgedRefresh || TerminalFirstFrame.awaits(self)
    }

    /// Invokes `body` once the incoming terminal has landed its target-size frame, and its first frame when it
    /// has shown none (immediately when no resize or purge redraw is pending and it shows a frame).
    public func whenRevealPainted(_ body: @escaping () -> Void) {
        guard let current, awaitsRevealPaint else { return body() }
        current.whenRedrawn(body); TerminalFirstFrame.watch(self)
        current.revealLayoutDone()
    }
}
