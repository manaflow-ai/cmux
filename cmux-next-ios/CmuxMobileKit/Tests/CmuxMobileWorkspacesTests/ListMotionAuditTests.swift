#if DEBUG
import CmuxMobileDesign
import CoreGraphics
import Testing

/// The volatility bench's strict motion check (`ListMotionAudit`): what counts as a row snapping,
/// resizing, popping in or vanishing on screen, and what does not (a scroll, a slide, a fade).
@Suite struct ListMotionAuditTests {
    typealias Row = ListMotionAudit.Row

    private func rows(_ tops: [(String, CGFloat)], height: CGFloat = 60) -> [Row] {
        tops.map { Row(id: $0.0, top: $0.1, height: height) }
    }

    private func frame(_ rows: [Row], leaving: Set<String> = [], judged: Bool = true) -> ListMotionAudit.Frame {
        ListMotionAudit.Frame(rows: rows, visibleTop: 100, visibleBottom: 800, leaving: leaving, judged: judged)
    }

    @Test func aScrollMovesEveryRowAndIsNoSnap() {
        var audit = ListMotionAudit()
        let ids = ["a", "b", "c", "d", "e"]
        for step in 0..<20 {
            let offset = CGFloat(step * step) * 3
            let found = audit.add(frame(rows(ids.enumerated().map { ($1, 200 + CGFloat($0) * 60 - offset) })))
            #expect(found.isEmpty, "step \(step): \(found)")
        }
    }

    @Test func aReorderWithNoAnimationSnaps() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320), ("d", 380), ("e", 440)])))
        // c and a trade places at once.
        let found = audit.add(frame(rows([("c", 200), ("b", 260), ("a", 320), ("d", 380), ("e", 440)])))
        #expect(Set(found.filter { $0.kind == .snap }.map(\.id)) == ["a", "c"])
    }

    @Test func aRowGrowingAbovePushesTheRowsBelowWithASnap() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320), ("d", 380), ("e", 440), ("f", 500)])))
        var next = rows([("a", 200), ("b", 260), ("c", 340), ("d", 400), ("e", 460), ("f", 520)])
        next[1].height = 80
        let found = audit.add(frame(next))
        #expect(found.contains { $0.kind == .resize && $0.id == "b" })
        // Four of six rows moved 20 pt: the median is the move, so the two that stayed read as snapped.
        #expect(found.contains { $0.kind == .snap })
    }

    @Test func aSlideOnAnEaseCurveIsNoSnap() {
        var audit = ListMotionAudit()
        let distance: CGFloat = 300
        let steps = 18
        for i in 0...steps + 2 {
            let t = min(1, Double(i) / Double(steps))
            let eased = CGFloat(t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2)
            var moving = Row(id: "m", top: 200 + distance * eased, height: 60)
            moving.movesAnimated = i <= steps
            let still = rows([("a", 600), ("b", 660), ("c", 720)])
            let found = audit.add(frame([moving] + still))
            #expect(found.isEmpty, "frame \(i): \(found)")
        }
    }

    /// Most rows on screen sliding down together (a row came above them) and three still rows
    /// above them: the still rows are the list's motion, not the slide's median (burst-40 read
    /// them as snapping 13.8 pt, then 5.5 pt, a slide's steps).
    @Test func stillRowsAboveAGroupThatSlidesAreNoSnap() {
        var audit = ListMotionAudit()
        let still = rows([("a", 200), ("b", 260), ("c", 320)])
        let sliding = ["d", "e", "f", "g", "h"]
        for (i, shift) in [CGFloat(0), 2, 8, 21.8, 35.6, 46, 53, 58, 60, 61.3].enumerated() {
            let moving = sliding.enumerated().map { Row(id: $1, top: 380 + CGFloat($0) * 60 + shift, height: 60, movesAnimated: true) }
            let found = audit.add(frame(still + moving))
            #expect(found.isEmpty, "frame \(i): \(found)")
        }
    }

    @Test func aRowThatAppearsMidScreenWithNoFadePops() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        let found = audit.add(frame(rows([("a", 200), ("n", 400), ("b", 260), ("c", 320)])))
        #expect(found == [ListMotionAudit.Finding(kind: .pop, id: "n", points: 0)])
        var fading = ListMotionAudit()
        _ = fading.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        let faded = fading.add(frame(rows([("a", 200), ("b", 260), ("c", 320)]) + [Row(id: "n", top: 400, height: 60, opacity: 0.1, fadesAnimated: true)]))
        #expect(faded.isEmpty)
    }

    @Test func aRowScrolledInPastAnEdgeIsNoPop() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320), ("d", 760)])))
        // A fast scroll up the list by 90 pt: "e" comes in from the bottom edge in one frame.
        let found = audit.add(frame(rows([("a", 110), ("b", 170), ("c", 230), ("d", 670), ("e", 730)])))
        #expect(found.isEmpty)
    }

    @Test func aRowThatGoesWithNoCopyVanishes() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        #expect(audit.add(frame(rows([("a", 200), ("c", 320)]))).contains { $0.kind == .vanish && $0.id == "b" })
        var copied = ListMotionAudit()
        _ = copied.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        #expect(copied.add(frame(rows([("a", 200), ("c", 320)]), leaving: ["b"])).isEmpty)
    }

    @Test func anUnjudgedFrameFindsNothingAndTheNextStartsAfresh() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260)])))
        #expect(audit.add(frame(rows([("b", 200), ("a", 260)]), judged: false)).isEmpty)
        #expect(audit.add(frame(rows([("b", 200), ("a", 260)]))).isEmpty)
    }
}
#endif
