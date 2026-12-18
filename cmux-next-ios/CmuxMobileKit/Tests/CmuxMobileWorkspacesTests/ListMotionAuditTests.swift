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

    private func frame(_ rows: [Row], leaving: Set<String> = [], judged: Bool = true,
                       ghosts: [ListMotionAudit.Ghost] = []) -> ListMotionAudit.Frame {
        ListMotionAudit.Frame(rows: rows, visibleTop: 100, visibleBottom: 800, leaving: leaving, judged: judged, ghosts: ghosts)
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
            // The row that came above them fades in where they slide away from.
            let came = i == 0 ? [] : [Row(id: "n", top: 380, height: 61.3, opacity: 0.1, fadesAnimated: true)]
            let found = audit.add(frame(still + came + moving))
            #expect(found.isEmpty, "frame \(i): \(found)")
        }
    }

    @Test func aRowThatAppearsMidScreenWithNoFadePops() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        let found = audit.add(frame(rows([("a", 200), ("n", 380), ("b", 260), ("c", 320)])))
        #expect(found == [ListMotionAudit.Finding(kind: .pop, id: "n", points: 0)])
        var fading = ListMotionAudit()
        _ = fading.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        let faded = fading.add(frame(rows([("a", 200), ("b", 260), ("c", 320)]) + [Row(id: "n", top: 380, height: 60, opacity: 0.1, fadesAnimated: true)]))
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
        #expect(copied.add(frame(rows([("a", 200), ("c", 320)]), leaving: ["b"], ghosts: [Ghost(id: "b", top: 260, height: 60)])).isEmpty)
    }

    /// A scroll faster than a screen a frame (the system's scroll to the top of a long list): no
    /// row is in both frames, and the offset says the list moved. Steady-545 read nine pops and
    /// nine vanishes in that one frame (2026-12-17).
    @Test func aScrollOfMoreThanAScreenAFrameIsNoPopOrVanish() {
        var audit = ListMotionAudit()
        var first = frame(rows([("a", 200), ("b", 260), ("c", 320)]))
        first.offset = 9000
        _ = audit.add(first)
        var next = frame(rows([("x", 210), ("y", 270), ("z", 330)]))
        next.offset = 8100
        #expect(audit.add(next).isEmpty)
        // The same rows replaced with the list where it was: every one pops or vanishes.
        var still = ListMotionAudit()
        _ = still.add(first)
        next.offset = 9000
        #expect(still.add(next).count == 6)
    }

    // MARK: Copies of leaving rows, gaps

    typealias Ghost = ListMotionAudit.Ghost

    /// A removed row's copy fades where the row was while the rows under it slide up over it.
    @Test func aCopyThatFadesInPlaceUnderRowsThatSlideIsClean() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320), ("d", 380)])))
        for (i, shift) in [CGFloat(0), 2, 8, 21, 35, 46, 53, 58, 60].enumerated() {
            let sliding = [Row(id: "c", top: 320 - shift, height: 60, movesAnimated: true),
                           Row(id: "d", top: 380 - shift, height: 60, movesAnimated: true)]
            let ghost = Ghost(id: "b", top: 260, height: 60, opacity: Float(1 - shift / 60))
            let found = audit.add(frame(rows([("a", 200)]) + sliding, leaving: i == 0 ? ["b"] : [], ghosts: [ghost]))
            #expect(found.isEmpty, "frame \(i): \(found)")
        }
    }

    /// The copy jumps a header's height up, onto the row above it, and leaves its place empty
    /// (burst-40, 2026-12-17: a later change moved the list's offset and not the copy).
    @Test func aCopyThatJumpsSnapsOverlapsAndLeavesAGap() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320), ("d", 380)])))
        _ = audit.add(frame(rows([("a", 200), ("c", 320), ("d", 380)]), leaving: ["b"], ghosts: [Ghost(id: "b", top: 260, height: 60)]))
        let found = audit.add(frame(rows([("a", 200), ("c", 320), ("d", 380)]), ghosts: [Ghost(id: "b", top: 218, height: 60, opacity: 0.9)]))
        #expect(found.contains { $0.kind == .ghostSnap && $0.id == "b" && $0.points == -42 })
        #expect(found.contains { $0.kind == .overlap && $0.id == "b" })
        #expect(found.contains { $0.kind == .gap && $0.points == 42 })
        // Counted once, not once a frame.
        let next = audit.add(frame(rows([("a", 200), ("c", 320), ("d", 380)]), ghosts: [Ghost(id: "b", top: 218, height: 60, opacity: 0.8)]))
        #expect(next.isEmpty, "\(next)")
    }

    /// A copy moves with the list under a scroll: no snap.
    @Test func aCopyThatScrollsWithTheListIsClean() {
        var audit = ListMotionAudit()
        for step in 0..<8 {
            let offset = CGFloat(step * step) * 5
            let found = audit.add(frame(rows([("a", 200 - offset), ("c", 320 - offset), ("d", 380 - offset)]),
                                        ghosts: [Ghost(id: "b", top: 260 - offset, height: 60, opacity: 0.7)]))
            #expect(found.isEmpty, "step \(step): \(found)")
        }
    }

    /// Rows that move apart with nothing drawn between them: a gap, once.
    @Test func rowsThatPartWithNothingBetweenThemLeaveAGap() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260), ("c", 320)])))
        let moved = [Row(id: "c", top: 330, height: 60, movesAnimated: true)]
        let found = audit.add(frame(rows([("a", 200), ("b", 260)]) + moved))
        #expect(found == [ListMotionAudit.Finding(kind: .gap, id: "c", points: 10)])
    }

    @Test func anUnjudgedFrameFindsNothingAndTheNextStartsAfresh() {
        var audit = ListMotionAudit()
        _ = audit.add(frame(rows([("a", 200), ("b", 260)])))
        #expect(audit.add(frame(rows([("b", 200), ("a", 260)]), judged: false)).isEmpty)
        #expect(audit.add(frame(rows([("b", 200), ("a", 260)]))).isEmpty)
    }

    // MARK: Exact curves

    typealias Curve = ListMotionAudit.Curve

    private func curved(_ id: String, model: CGFloat, slides: [Curve.Slide] = [], drawn: CGFloat) -> Row {
        Row(id: id, top: drawn, height: 60, movesAnimated: !slides.isEmpty, curve: Curve(model: model, slides: slides))
    }

    private func at(_ rows: [Row], time: CFTimeInterval) -> ListMotionAudit.Frame {
        ListMotionAudit.Frame(rows: rows, visibleTop: 100, visibleBottom: 800, time: time)
    }

    /// A row moved 800 pt in the model with a slide from its old place, read at an uneven frame
    /// pace (16, 28, 19, 33 ms): the curve has no jump, whatever its steps (burst-40 read such a
    /// slide as snapping 74 pt between two frames 19 ms apart, 2026-12-17).
    @Test func aLongSlideAtAnUnevenPaceIsNoSnap() {
        var audit = ListMotionAudit()
        let still = (0..<5).map { curved("s\($0)", model: 100 + CGFloat($0) * 60, drawn: 100 + CGFloat($0) * 60) }
        let slide = Curve.Slide(property: .place, from: 800, begin: nil, duration: 0.3)
        _ = audit.add(at(still + [curved("m", model: 900, drawn: 900)], time: 10))
        var t: CFTimeInterval = 10.016
        // (The row slides in over an empty part of the screen: the gap it leaves there is not this test's.)
        var found = audit.add(at(still + [curved("m", model: 100, slides: [slide], drawn: 900)], time: t)).filter { $0.kind != .gap }
        #expect(found.isEmpty, "\(found)")
        var begun = slide
        begun.begin = t
        for gap in [0.028, 0.019, 0.033, 0.016, 0.040, 0.017, 0.025, 0.050, 0.016, 0.070] {
            t += gap
            let drawn = Curve(model: 100, slides: [begun]).top(at: t, frameTime: t)
            found = audit.add(at(still + [curved("m", model: 100, slides: [begun], drawn: drawn)], time: t)).filter { $0.kind != .gap }
            #expect(found.isEmpty, "at \(t): \(found)")
        }
    }

    /// The same move with no slide, and a slide taken off halfway: both jump on screen.
    @Test func aModelMoveWithNoSlideOrASlideTakenOffSnaps() {
        var audit = ListMotionAudit()
        let still = (0..<5).map { curved("s\($0)", model: 100 + CGFloat($0) * 60, drawn: 100 + CGFloat($0) * 60) }
        _ = audit.add(at(still + [curved("m", model: 700, drawn: 700)], time: 1))
        var found = audit.add(at(still + [curved("m", model: 400, drawn: 400)], time: 1.016))
        #expect(found.contains { $0.kind == .snap && $0.id == "m" })

        audit = ListMotionAudit()
        let slide = Curve.Slide(property: .place, from: 300, begin: 2, duration: 0.3)
        _ = audit.add(at(still + [curved("m", model: 400, slides: [slide], drawn: 550)], time: 2.15))
        found = audit.add(at(still + [curved("m", model: 400, drawn: 400)], time: 2.166))
        #expect(found.contains { $0.kind == .snap && $0.id == "m" })
    }

    /// A scroll's step, and the list put elsewhere at once, read as the whole list's jump; rows
    /// that slide to a new place read none.
    @Test func theWholeListsJumpIsItsMoveAsDrawn() {
        var audit = ListMotionAudit()
        func list(_ shift: CGFloat, slide: Curve.Slide? = nil) -> [Row] {
            (0..<6).map { curved("r\($0)", model: 100 + CGFloat($0) * 60 + shift, slides: slide.map { [$0] } ?? [], drawn: 0) }
        }
        _ = audit.add(at(list(0), time: 3))
        _ = audit.add(at(list(-15), time: 3.016))
        #expect(audit.wholeJump == -15)
        _ = audit.add(at(list(46.3), time: 3.033))
        #expect(audit.wholeJump == 61.3)
        // Every row a line lower in the model, each sliding there from where it was: no jump.
        _ = audit.add(at(list(107.6, slide: Curve.Slide(property: .place, from: -61.3, begin: nil, duration: 0.3)), time: 3.05))
        #expect(abs(audit.wholeJump ?? 1) < 0.001)
    }

    /// A scroll moves every model top together: no row jumps against the others.
    @Test func aScrollWithSlidesRunningIsNoSnap() {
        var audit = ListMotionAudit()
        let slide = Curve.Slide(property: .place, from: -61.3, begin: 5, duration: 0.3)
        for step in 0..<12 {
            let t = 5 + Double(step) * 0.016
            let offset = CGFloat(step * step) * 4
            var rows = (0..<6).map { curved("r\($0)", model: 100 + CGFloat($0) * 60 - offset, drawn: 0) }
            rows[2] = curved("r2", model: 220 - offset, slides: [slide], drawn: 0)
            let found = audit.add(at(rows, time: t))
            #expect(found.isEmpty, "step \(step): \(found)")
        }
    }
}
#endif
