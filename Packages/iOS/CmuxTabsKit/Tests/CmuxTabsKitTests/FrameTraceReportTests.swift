@testable import CmuxTabsKit
import Testing

/// The frame probe's reading of a transition (`FrameTraceReport`): a page sliding in once is clean;
/// a vertical jump, a second move, a swapped view, a pop-in, an empty page and a long frame are each
/// named at their frame.
struct FrameTraceReportTests {
    private typealias Mark = FrameTrace.Mark

    private func mark(x: Double, y: Double = 0, h: Double = 800, alpha: Double = 1, instance: Int = 1) -> Mark {
        Mark(x: x, y: y, w: 400, h: h, alpha: alpha, instance: instance)
    }

    private func trace(_ pages: [Mark?], terminal: [Mark?]? = nil, dt: [Double]? = nil) -> FrameTrace {
        var t = FrameTrace(label: "test", frameMs: 8.33)
        for (i, page) in pages.enumerated() {
            var marks: [String: Mark] = [:]
            if let page { marks["page.p"] = page }
            if let terminal, let term = terminal[i] { marks["terminal.surface@page.p"] = term }
            let d = dt?[i] ?? 8.33
            t.frames.append(.init(t: Double(i) * 8.33, dt: d, marks: marks))
        }
        return t
    }

    @Test func oneSlideInIsClean() {
        let xs: [Double] = [400, 300, 180, 90, 40, 12, 3, 0, 0, 0]
        let r = FrameTraceReport.make(trace(xs.map { mark(x: $0) }, terminal: xs.map { mark(x: $0) }))
        #expect(r.problems.isEmpty)
        #expect(r.hitches == 0)
    }

    @Test func verticalJumpAndSecondMoveAreNamed() {
        let marks = [mark(x: 400), mark(x: 200), mark(x: 0), mark(x: 0), mark(x: 0), mark(x: 0, y: 26), mark(x: 0, y: 26),
                     mark(x: 0, y: 26), mark(x: -30, y: 26), mark(x: 0, y: 26)]
        let kinds = FrameTraceReport.make(trace(marks)).problems.map(\.kind)
        #expect(kinds.contains("jump"))
        #expect(kinds.contains("twice"))
        #expect(kinds.contains("reverse"))
    }

    @Test func swapPopAndEmptyAreNamed() {
        let pages = Array(repeating: mark(x: 0), count: 6)
        let terminal: [Mark?] = [nil, mark(x: 0, instance: 1), mark(x: 0, instance: 1), nil, mark(x: 0, instance: 2), mark(x: 0, instance: 2)]
        let r = FrameTraceReport.make(trace(pages, terminal: terminal))
        let kinds = Set(r.problems.map(\.kind))
        #expect(kinds.contains("pop"))
        #expect(kinds.contains("empty"))
        #expect(r.problems.contains { $0.kind == "empty" && $0.frame == 3 })
    }

    /// The tab left and the tab arriving each draw a `terminal.surface`: both are kept, each named by
    /// its own page (a probe that told same-named views apart first kept one and called the other
    /// page empty, I24 2026-12-03).
    @Test func twoPagesTerminalsAreBothKept() {
        let left = Mark(x: 0, y: 0, w: 400, h: 800, alpha: 1, instance: 1)
        let arriving = Mark(x: 400, y: 0, w: 400, h: 800, alpha: 1, instance: 2)
        let marks = FrameTrace.marks([("page.a", left), ("page.b", arriving),
                                      ("terminal.surface", arriving), ("terminal.surface", left)])
        #expect(marks["terminal.surface@page.a"] == left)
        #expect(marks["terminal.surface@page.b"] == arriving)
        #expect(marks["terminal.surface"] == nil)
    }

    /// A page beside the screen (one page width away) that leaves the row is not seen to go.
    @Test func offScreenVanishIsNoPop() {
        let pages: [Mark?] = [mark(x: -400), nil, nil]
        #expect(FrameTraceReport.make(trace(pages)).problems.isEmpty)
        let seen: [Mark?] = [mark(x: -120), nil, nil]
        #expect(FrameTraceReport.make(trace(seen)).problems.contains { $0.kind == "pop" && $0.frame == 1 })
    }

    /// A takeover holds the placeholder's page (`terminal.held@page.X`) over the live page until the
    /// live page draws: the terminal swapping and the cover going under it are not seen, the held
    /// marker is the page already on screen under a new name (no pop), and its fade out is clean.
    /// The same swap with nothing held over it is a swap and a pop (I24, before the hold).
    @Test func changesUnderAHeldPageAreNotSeen() {
        func frames(held: Bool) -> FrameTrace {
            var t = FrameTrace(label: "test", frameMs: 16.67)
            let page = mark(x: 0)
            // 0-1: placeholder page (surface 1, cover). 2-4: takeover, held (surface 2 under it, the
            // cover gone). 5-7: the held page fades out. 8: the live page alone.
            let heldAlpha: [Double?] = [nil, nil, 1, 1, 1, 0.6, 0.25, 0.02, nil]
            for i in 0..<heldAlpha.count {
                var marks: [String: Mark] = ["page.p": page]
                marks["terminal.surface@page.p"] = mark(x: 0, instance: i < 2 ? 1 : 2)
                if i < 2 {
                    marks["terminal.cover@page.p"] = mark(x: 0, instance: 3)
                } else if held, let a = heldAlpha[i] {
                    // The placeholder's cover, held with its page (renamed with it).
                    marks["terminal.heldcover@page.p"] = mark(x: 0, alpha: a, instance: 3)
                }
                if held, let a = heldAlpha[i] { marks["terminal.held@page.p"] = mark(x: 0, alpha: a, instance: 4) }
                t.frames.append(.init(t: Double(i) * 16.67, dt: 16.67, marks: marks))
            }
            return t
        }
        #expect(FrameTraceReport.make(frames(held: true)).problems.isEmpty)
        let bare = Set(FrameTraceReport.make(frames(held: false)).problems.map(\.kind))
        #expect(bare.contains("swap"))
        #expect(bare.contains("pop"))
        #expect(FrameTraceReport.heldName(over: "terminal.surface@page.p") == "terminal.held@page.p")
        #expect(FrameTraceReport.heldName(over: "terminal.held@page.p") == nil)
        #expect(FrameTraceReport.heldName(over: "terminal.heldcover@page.p") == nil)
        #expect(FrameTraceReport.heldName(over: "page.p") == nil)
    }

    @Test func longFramesAreHitches() {
        let r = FrameTraceReport.make(trace(Array(repeating: mark(x: 0), count: 4), dt: [8.33, 8.33, 41.6, 8.33]))
        #expect(r.hitches == 1)
        #expect(abs(r.hitchMs - (41.6 - 8.33)) < 0.01)
    }
}
