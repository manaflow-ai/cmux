#if os(iOS)
import CmuxMetalListCore
import QuartzCore

/// A change's motion begins at the display time of the first frame that draws it, as Core Animation begins an animation
/// at the commit that adds it: that frame shows the change at its start. The engine began it at its clock, which
/// stands at the change or at the last frame's display time, and the display link's next frame samples at its own
/// display time a refresh or more later: the Metal list's first frame of a change was already part way in. The unfold
/// clip at 711f396f, frame by frame: the UIKit list's first frame drew the header without its count and the rows still
/// (progress 0), then 0.05, 0.15, 0.29; the Metal list's drew 0.02, 0.11, 0.24, a frame ahead of it.
extension MetalListView {
    /// Where the display link's next frame shows: in a tick, this tick's frame; else the next refresh after now on the
    /// grid of display times the link has drawn, then a refresh on (a tick's frame shows a refresh after it fires).
    /// Nil before the link has drawn.
    func firstFrameTime(now: CFTimeInterval = CACurrentMediaTime()) -> CFTimeInterval? {
        Self.firstFrameTime(now: now, lastShown: lastShown, refresh: refreshInterval, ticking: ticking)
    }

    public nonisolated static func firstFrameTime(now: CFTimeInterval, lastShown: CFTimeInterval,
                                                  refresh: CFTimeInterval, ticking: Bool) -> CFTimeInterval? {
        guard lastShown > 0, refresh > 0 else { return nil }
        if ticking { return lastShown }
        let fired = lastShown + ((now - lastShown) / refresh).rounded(.down) * refresh + refresh
        return fired + refresh
    }

    /// Before an animated change: the engine's clock moves to half a refresh before the next frame shows, so the
    /// change's motion begins there and that frame draws it at its start (a spring 8 ms in has not moved), and a grid
    /// read a little late never draws the start twice. Motion in flight is not moved: that frame steps it to its own
    /// display time, past this one.
    func startsAtFirstFrame() {
        guard let first = firstFrameTime() else { return }
        engine.advance(to: first - refreshInterval / 2)
    }
}
#endif
