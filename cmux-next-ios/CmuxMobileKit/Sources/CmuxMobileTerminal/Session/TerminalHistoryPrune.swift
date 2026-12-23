import CoreGraphics
import Foundation

/// Ghostty prunes its oldest scrollback rows a page at a time once the
/// scrollback is at its cap: the total drops by hundreds of rows, and a
/// viewport in the scrollback keeps its rows, so its reported top drops by
/// the same count. Every absolute row the phone holds (the reading anchor,
/// the presented and requested viewport tops, the document, the scroll
/// offset) must move up by it, or a reset reads the mark at the old row
/// number, rows lower in the text (VERIFY-round5 V2-3), and a fling over the
/// shorter document runs into its end (V5-2).
struct TerminalHistoryPrune {
    /// The rows pruned between two scrollbar reports, or nil when the change
    /// is something else: a request of ours (the old report was not the one
    /// asked for, or the history did not shrink), a `clear` (the history is
    /// gone), a viewport that followed the output, or a viewport that fell
    /// by far more than the history shrank.
    ///
    /// `appendedLately` (rows that came since the last report, by the rate of the reports before
    /// it; nil: do not guess) allows
    /// a prune to be read while a request is out. A page in motion asks for a new viewport
    /// every frame or two, so the last report is seldom the viewport asked for, and a prune
    /// in a fling went unread: Ghostty then took the next request as a row of its new
    /// numbering and the page showed rows a pruned page (about 880 rows) from the reader's.
    /// The report after such a prune is one of three: the old viewport moved up by the prune
    /// (the request not yet in it), the requested one moved up by it (asked for before the
    /// prune), or the requested row itself (asked for after it: the offsets say nothing, and
    /// the prune is the shrink and the rows a report adds). The first two are told apart by
    /// the rows each says were appended (the one nearer `appendedLately`). The caller checks
    /// the answer against rows it read
    /// (`TerminalViewController.verifiedPrune`).
    ///
    /// `endRequested`: the last request was for the newest rows by name (Jump to bottom's glide). A
    /// report that has the viewport there for the first time can have a prune in it too, and is
    /// read as one of a page that follows. The other way round, a page that followed and was asked for
    /// a row since, is read as a page in motion.
    static func prunedRows(previousTotal: Int, previousOffset: Int, total: Int, offset: Int,
                           requestedTop: Int, rows: Int, appendedLately: Int? = nil, earlierTops: [Int] = [],
                           endRequested: Bool = false) -> Int? {
        // Following (VERIFY-round8 claim 1b): the viewport is the active area
        // before and after, so it moved with the end, not with the rows. The
        // frame on screen (the old end) is the total's shrink higher in the
        // new numbering: that is how far everything held moves up, so the
        // page shows the same frame at the same place until the next present
        // (the rows appended meanwhile are not in that frame yet).
        let followed = previousOffset == previousTotal - rows
        if followed || endRequested, offset == total - rows, total < previousTotal, total > rows {
            return previousTotal - total
        }
        guard total < previousTotal, total > rows, !followed || appendedLately != nil else { return nil }
        let shrink = previousTotal - total
        // pruned = shrink + rows appended meanwhile: the prune dominates.
        func rowsAppended(with pruned: Int) -> Int? {
            let appended = pruned - shrink
            return pruned > 0 && appended >= 0 && appended * 2 <= pruned ? appended : nil
        }
        if previousOffset == requestedTop, !followed {
            let pruned = previousOffset - offset
            return rowsAppended(with: pruned) == nil ? nil : pruned
        }
        // A request is out. (Not a clear and reprint: most of the rows went, and the caller
        // guesses only for a viewport still pinned.)
        guard let appendedLately, requestedTop >= 0, shrink < total else { return nil }
        let byTheCounts = shrink + min(max(0, appendedLately), shrink)
        if offset == requestedTop { return byTheCounts }
        // (`earlierTops`: the requests before the last one; a report can be of any of them.)
        var best: (pruned: Int, off: Int)?
        for top in (followed ? [] : [previousOffset]) + [requestedTop] + earlierTops {
            guard let appended = rowsAppended(with: top - offset) else { continue }
            let off = abs(appended - appendedLately)
            if let found = best, found.off <= off { continue }
            best = (top - offset, off)
        }
        // A viewport none of them explains (moved by something else): the rows were pruned all the same.
        return best?.pruned ?? byTheCounts
    }
}

/// The rows of the frame on screen (the surface's viewport, placed at
/// `presentedTop`). A scroll whose visible rows it does not cover would show
/// the page's black background until Ghostty presents a frame for them
/// (VERIFY-round5 V5-1), so it waits for that frame.
struct TerminalFrameCover: Equatable {
    var presentedTop: Int
    var surfaceRows: Int

    func covers(visibleTop: Int, visibleBottom: Int) -> Bool {
        visibleTop >= presentedTop && visibleBottom <= presentedTop + surfaceRows
    }

    /// None of the visible rows are in the frame: a jump, not a step.
    func isDisjoint(visibleTop: Int, visibleBottom: Int) -> Bool {
        visibleBottom <= presentedTop || visibleTop >= presentedTop + surfaceRows
    }
}

/// When the page may move to a scroll target (VERIFY-round8 claim 1a): only
/// to rows the frame on screen covers. Otherwise the last good frame stays
/// where it is and the move waits for Ghostty's frame for the target, which
/// places itself (`surfacePresented`) before the page moves in the same
/// transaction. A wait that outlives its display-frame fallback keeps the
/// old frame until `maxWait`; only then does the page move regardless (the
/// page goes only as far as that frame's rows reach).
struct TerminalScrollGate {
    /// The longest a move waits for its frame (T-SCROLL-09: the bottom within 400 ms of the tap).
    static let maxWait: TimeInterval = 0.3

    /// The frame on screen covers the target's visible rows (rows outside
    /// the document are the page's own background).
    static func movesNow(cover: TerminalFrameCover, visibleTop: Int, visibleBottom: Int, documentRows: Range<Int>) -> Bool {
        TerminalBlankWatch.covers(presentedTop: cover.presentedTop, surfaceRows: cover.surfaceRows, visibleTop: visibleTop,
                                  visibleBottom: visibleBottom, documentRows: documentRows)
    }

    /// While a move waits (qa11 wt-fling-b): Ghostty's new frame replaced
    /// the one on screen and was placed where its rows belong, and it no
    /// longer covers the page at `current` (content y; `frame` is the
    /// surface's span, `document` the document's, `viewport` the page's
    /// height). The page then goes to the offset nearest `target` whose
    /// rows that frame shows; nil while the frame still covers the page
    /// (keep waiting). Rows outside the document are the page's own
    /// background.
    static func interimOffset(frame: Range<CGFloat>, document: Range<CGFloat>, current: CGFloat, target: CGFloat,
                              viewport: CGFloat) -> CGFloat? {
        func covered(_ y: CGFloat) -> Bool {
            let lower = max(y, document.lowerBound), upper = min(y + viewport, document.upperBound)
            guard upper > lower else { return true }
            return lower >= frame.lowerBound - 0.5 && upper <= frame.upperBound + 0.5
        }
        guard !covered(current) else { return nil }
        let high = max(frame.lowerBound, frame.upperBound - viewport)
        return min(max(target, frame.lowerBound), high)
    }

    /// A wait reached its display-frame limit: move now? Only to rows the
    /// frame on screen covers, however long the wait (qa11 wt-fling-c/d: the
    /// forced move at `maxWait` showed 3 black frames). Past `maxWait` the
    /// page goes to the frame's rows nearest the target (`fallbackOffset`).
    static func fallbackMoves(covered: Bool, waited: TimeInterval) -> Bool {
        covered
    }

    /// The offset a viewport request is made for: while a move waits, its
    /// target's rows (qa11 wt-fling-c/d: a report or an inset change asked
    /// again for the reader's rows after the end was asked for, and that
    /// frame then replaced the end's under a page already at the end).
    static func requestOffset(awaiting: Bool, current: CGFloat, target: CGFloat?) -> CGFloat {
        guard awaiting, let target else { return current }
        return target
    }

    /// UIKit moved the page past the rows the frame on screen holds (the scroll indicator
    /// dragged: a hundred rows or more per display frame, and the frame for a viewport comes a
    /// display frame after it is asked for). UIKit owns the offset then, so the frame goes with
    /// the page instead of the page waiting for the frame: its top (content y) where its rows
    /// belong (`frame`) when they cover the page's rows inside the document, else moved the
    /// least that covers them. The page shows the frame's rows nearest its own until the frame
    /// for them is presented, never its background where the terminal has rows.
    static func coveringTop(frame: Range<CGFloat>, document: Range<CGFloat>, page: Range<CGFloat>) -> CGFloat {
        let lower = max(page.lowerBound, document.lowerBound), upper = min(page.upperBound, document.upperBound)
        let height = frame.upperBound - frame.lowerBound
        guard upper > lower, height >= upper - lower else { return frame.lowerBound }
        if frame.lowerBound > lower { return lower }
        if frame.upperBound < upper { return upper - height }
        return frame.lowerBound
    }

    /// Past `maxWait`: the offset nearest `target` whose rows the frame on
    /// screen (`frame`, content y) shows, so the page makes progress without
    /// leaving the rows it has.
    static func fallbackOffset(frame: Range<CGFloat>, target: CGFloat, viewport: CGFloat) -> CGFloat {
        min(max(target, frame.lowerBound), max(frame.lowerBound, frame.upperBound - viewport))
    }
}
