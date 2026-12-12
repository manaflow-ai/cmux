#if os(iOS) && DEBUG
import CoreGraphics

/// The rows the bench holds a transcript to once a scroll has brought it to the top of what is
/// loaded (`topRestShiftMax`, `topRestLostFrames`, `topRestFrames`): the rows on screen then, and
/// where each was drawn. The page above lands after that and may move none of them.
///
/// The rows are taken from the first frame that shows the transcript at the top. A page that
/// arrives at once can land in the very frame the scroll takes its last step, so no frame shows
/// the top without it: the scroll's ease-out moves a third of a point a frame at its end, the
/// frame before was 0.67 pt short, and the next showed the new page already (2026-12-10: the
/// second tap of `testAStatusBarTapEndsAtTheTopOfWhatIsLoaded` read 0 frames at the top and
/// failed, with nothing out of place on screen). Then the rows are those of the last frame within
/// `nearGap` of the top, each where the scroll's last step puts it.
struct ChiefBenchTopRest: Equatable {
    /// A frame this close to the top is among the scroll's last steps.
    static let nearGap: CGFloat = 1

    /// What one frame says once the rows are known.
    enum Verdict: Equatable {
        /// No rows to hold this frame to yet, or a finger or a scripted scroll moves it.
        case notJudged
        /// The furthest any of the rows is from its place; nil when none of them is on screen.
        case held(furthest: CGFloat?)
    }

    private(set) var rows: [String: CGFloat]?
    private var near: [String: CGFloat]?

    /// One display frame. `tops`: the rows on screen and where each is drawn. `topGap`: how far
    /// the transcript is from the top of what is loaded. `away`: it has left the newest message
    /// and shows rows. `steady`: no finger on it and no scripted scroll.
    mutating func frame(tops: [String: CGFloat], topGap: CGFloat, away: Bool, steady: Bool) -> Verdict {
        guard steady else {
            near = nil
            return .notJudged
        }
        if rows == nil {
            guard away, !tops.isEmpty else {
                near = nil
                return .notJudged
            }
            if topGap <= 0.5 {
                rows = tops
                near = nil
                return .notJudged
            }
            if topGap <= Self.nearGap {
                near = tops.mapValues { $0 + topGap }
                return .notJudged
            }
            guard let near else { return .notJudged }
            rows = near
            self.near = nil
        }
        var furthest: CGFloat?
        for (id, top) in rows ?? [:] {
            guard let now = tops[id] else { continue }
            furthest = max(furthest ?? 0, abs(now - top))
        }
        return .held(furthest: furthest)
    }
}
#endif
