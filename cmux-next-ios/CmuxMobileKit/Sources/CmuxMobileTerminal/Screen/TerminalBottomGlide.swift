#if os(iOS)
import UIKit

/// Jump to bottom's scroll (CMUX-10): from the page's offset to the live
/// bottom over `duration`, ease-out, re-reading the bottom every frame so
/// output that arrives meanwhile is where it lands. Farther than
/// `maxDistance`, it first waits (up to `waitFrames`) for the frame that draws
/// the rows `maxDistance` above the bottom, moves there, then glides.
///
/// While output streams, the newest rows are in the document a display frame
/// or more before the frame that draws them is presented. The glide goes no
/// lower than the frame on screen reaches (`reach`), so its last steps never
/// show the page's background where those rows belong (Aziz, 2026-12-14: with
/// a busy agent, every Jump to bottom ended on 4 or 5 frames of blank rows);
/// its end follows the bottom, which waits for that frame as always.
@MainActor
final class BottomGlide {
    /// The farthest glide, in viewports; a longer scroll starts this far up.
    static let maxViewports: CGFloat = 1.5
    static let duration: CFTimeInterval = 0.32
    static let waitFrames = 8

    private weak var scrollView: UIScrollView?
    private let bottom: () -> CGFloat
    private let reach: () -> CGFloat
    private let covered: (CGFloat) -> Bool
    private let prepare: (CGFloat) -> Void
    private let maxDistance: CGFloat
    private var from: CGFloat = 0
    private var startTime: CFTimeInterval = 0
    private var waitingFor: CGFloat?
    private var waited = 0
    private var link: CADisplayLink?
    var onEnd: (() -> Void)?

    init(scrollView: UIScrollView, bottom: @escaping () -> CGFloat, reach: @escaping () -> CGFloat, maxDistance: CGFloat,
         covered: @escaping (CGFloat) -> Bool, prepare: @escaping (CGFloat) -> Void) {
        self.scrollView = scrollView
        self.bottom = bottom
        self.reach = reach
        self.maxDistance = maxDistance
        self.covered = covered
        self.prepare = prepare
    }

    func start() {
        guard let scrollView else { return finish() }
        let current = scrollView.contentOffset.y
        let end = bottom()
        if end - current > maxDistance {
            let entry = end - maxDistance
            waitingFor = entry
            prepare(entry)
        } else {
            from = current
        }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = .terminal
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// The offset whose rows the glide waits to be drawn before it moves.
    var pendingEntry: CGFloat? { waitingFor }

    /// Stopped by a drag, typing or another scroll: no `onEnd`.
    func cancel() {
        link?.invalidate()
        link = nil
        onEnd = nil
    }

    private func finish() {
        link?.invalidate()
        link = nil
        let end = onEnd
        onEnd = nil
        end?()
    }

    /// Ease-out cubic: fast off the mark, settling onto the bottom.
    static func progress(elapsed: CFTimeInterval, duration: CFTimeInterval) -> CGFloat {
        let t = CGFloat(min(max(elapsed / duration, 0), 1))
        return 1 - pow(1 - t, 3)
    }

    /// Where a step puts the page: the eased offset `aim`, no lower than the
    /// frame on screen reaches (`reach`), never back up from `current`, and
    /// never past the bottom (`end`: a `clear` mid-glide moved it up).
    static func stepOffset(aim: CGFloat, reach: CGFloat, current: CGFloat, end: CGFloat) -> CGFloat {
        min(end, max(current, min(aim, reach)))
    }

    /// A frame was presented and placed. A glide waiting for its entry's
    /// rows moves to them now, in the frame's own transaction.
    func framePlaced() {
        guard let scrollView, let entry = waitingFor, covered(entry) else { return }
        enter(entry, scrollView: scrollView, at: link?.targetTimestamp ?? CACurrentMediaTime())
    }

    private func enter(_ entry: CGFloat, scrollView: UIScrollView, at time: CFTimeInterval) {
        waitingFor = nil
        scrollView.contentOffset.y = entry
        from = entry
        startTime = time
    }

    // perf-hot: 0.1ms ios-terminal-scroll (every display frame of Jump to bottom's glide)
    @objc private func step(_ link: CADisplayLink) {
        guard let scrollView else { return finish() }
        if let entry = waitingFor {
            guard covered(entry) || waited >= Self.waitFrames else {
                waited += 1
                return
            }
            enter(entry, scrollView: scrollView, at: link.targetTimestamp)
            return
        }
        if startTime == 0 { startTime = link.timestamp }
        let p = Self.progress(elapsed: link.targetTimestamp - startTime, duration: Self.duration)
        let end = bottom()
        scrollView.contentOffset.y = Self.stepOffset(aim: from + (end - from) * p, reach: reach(), current: scrollView.contentOffset.y, end: end)
        if p >= 1 { finish() }
    }
}
#endif
