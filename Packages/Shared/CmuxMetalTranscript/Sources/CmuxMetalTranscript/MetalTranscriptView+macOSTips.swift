#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore
import QuartzCore

/// The transcript's tooltip (``TipBoard``): the transcript draws it, so it looks as the page's does and needs no window of its own.
extension MetalTranscriptNSView {
    /// The pointer moved to `point`; nil: off the transcript, or onto what stands over it.
    func rest(at point: CGPoint?) {
        if surface.tips.point(at: point, now: CACurrentMediaTime()) {
            setNeedsRedraw()
        } else if surface.tips.isWaiting {
            startLink()
        }
    }

    /// A press, a key or a menu.
    func dismissTip() {
        if surface.tips.dismiss() { setNeedsRedraw() }
    }
}
#endif
