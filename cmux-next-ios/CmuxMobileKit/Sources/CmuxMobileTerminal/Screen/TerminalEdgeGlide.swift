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
///
/// The status bar's tap glides to the first row the same way (`Edge.top`; Aziz, 2026-12-21, a
/// recording of a phone): UIKit's own scroll to the top crosses the whole session in 0.4 s
/// (3,100 rows: 7,000 pt in its first frame), and no frame of rows can be asked for and drawn at that pace.
/// The page was its background for 6 frames, then 12 frames of rows that were not where they
/// belong. It waits for the frame of the first rows' page, from any distance, then starts at
/// the lowest offset that frame covers (`farthest`) and goes no higher than the frame on
/// screen reaches. One frame for the whole glide: a request made mid-glide was drawn before
/// it was placed in one glide of three. A frame that does not come in `waitFrames` ends the
/// glide where the page is, and the screen goes to the first row without one.
@MainActor
final class EdgeGlide {
    /// Where a glide ends: the live bottom, or the first row held.
    enum Edge { case bottom, top }

    /// The farthest glide, in viewports; a longer scroll starts this far up.
    static let maxViewports: CGFloat = 1.5
    static let duration: CFTimeInterval = 0.32
    static let waitFrames = 8

    let edge: Edge
    private weak var scrollView: UIScrollView?
    private let end: () -> CGFloat
    private let reach: () -> CGFloat
    private let covered: (CGFloat) -> Bool
    private let prepare: (CGFloat) -> Void
    private let farthest: () -> CGFloat
    private let maxDistance: CGFloat
    private var from: CGFloat = 0
    private var startTime: CFTimeInterval = 0
    private var waitingFor: CGFloat?
    private var waited = 0
    private var link: CADisplayLink?
    var onEnd: (() -> Void)?

    /// `end`: the offset the glide lands on, read every frame. `reach`: the offset nearest `end`
    /// whose page the frame on screen covers. `farthest`: the offset farthest from `end` whose
    /// page it covers, where a glide to the first row starts.
    init(scrollView: UIScrollView, edge: Edge = .bottom, end: @escaping () -> CGFloat, reach: @escaping () -> CGFloat, maxDistance: CGFloat,
         covered: @escaping (CGFloat) -> Bool, prepare: @escaping (CGFloat) -> Void, farthest: @escaping () -> CGFloat = { .greatestFiniteMagnitude }) {
        self.scrollView = scrollView
        self.edge = edge
        self.end = end
        self.reach = reach
        self.maxDistance = maxDistance
        self.covered = covered
        self.prepare = prepare
        self.farthest = farthest
    }

    func start() {
        guard let scrollView else { return finish() }
        let current = scrollView.contentOffset.y
        let end = end()
        switch edge {
        case .bottom:
            if end - current > maxDistance {
                waitingFor = end - maxDistance
                prepare(end - maxDistance)
            } else {
                from = current
            }
        case .top:
            if covered(end) {
                enter(end, scrollView: scrollView, at: 0)
            } else {
                waitingFor = end
                prepare(end)
            }
        }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = .terminal
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// The offset whose rows the glide waits to be drawn before it moves.
    var pendingEntry: CGFloat? { waitingFor }

    /// The document's rows moved by `y` under the page, and the page with them (Ghostty pruned rows
    /// above it): the glide goes on from where it started in the rows, not in the document.
    func rowsMoved(by y: CGFloat) {
        from += y
        if edge == .bottom { waitingFor = waitingFor.map { $0 + y } }
    }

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
    /// To the first row, the same the other way up.
    static func stepOffset(edge: Edge = .bottom, aim: CGFloat, reach: CGFloat, current: CGFloat, end: CGFloat) -> CGFloat {
        switch edge {
        case .bottom: min(end, max(current, min(aim, reach)))
        case .top: max(end, min(current, max(aim, reach)))
        }
    }

    /// A frame was presented and placed. A glide waiting for its entry's
    /// rows moves to them now, in the frame's own transaction.
    func framePlaced() {
        guard let scrollView, let entry = waitingFor, covered(entry) else { return }
        enter(entry, scrollView: scrollView, at: link?.targetTimestamp ?? CACurrentMediaTime())
    }

    /// The awaited frame is on screen: the page moves to where the glide starts. To the
    /// bottom that is the offset awaited; to the first row, where the page is, or the lowest
    /// offset the first rows' frame covers when the page is below it.
    private func enter(_ awaited: CGFloat, scrollView: UIScrollView, at time: CFTimeInterval) {
        waitingFor = nil
        let current = scrollView.contentOffset.y
        let entry = edge == .bottom ? awaited : max(awaited, min(current, farthest(), awaited + maxDistance))
        if entry != current { scrollView.contentOffset.y = entry }
        from = entry
        startTime = time
    }

    // perf-hot: 0.1ms ios-terminal-scroll (every display frame of a glide to the bottom or to the first row)
    @objc private func step(_ link: CADisplayLink) {
        guard let scrollView else { return finish() }
        if let entry = waitingFor {
            guard covered(entry) || waited >= Self.waitFrames else {
                waited += 1
                return
            }
            // To the first row with no frame of it: the page stays on the rows it shows, and
            // the glide's end takes it there as the menu's Scroll to Top does.
            if edge == .top, !covered(entry) { return finish() }
            enter(entry, scrollView: scrollView, at: link.targetTimestamp)
            return
        }
        if startTime == 0 { startTime = link.timestamp }
        let p = Self.progress(elapsed: link.targetTimestamp - startTime, duration: Self.duration)
        let end = end()
        scrollView.contentOffset.y = Self.stepOffset(edge: edge, aim: from + (end - from) * p, reach: reach(), current: scrollView.contentOffset.y, end: end)
        if p >= 1 { finish() }
    }
}
#endif
