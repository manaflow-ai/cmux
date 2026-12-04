#if os(iOS)
import CmuxMobileWorkspaces
import CoreGraphics
import Foundation
import Testing

/// The Workspaces list's bar morphing into a workspace's (I38, Aziz 2026-12-03: "their toolbars
/// morphed and the overall navigation was seamless"): the shapes at each point of the push.
@Suite struct WorkspaceNavMorphTests {
    /// The list's trailing group (Filter and New Workspace) and the workspace's Tabs circle.
    private let group = CGRect(x: 290, y: 66, width: 96, height: 44)
    private let tabs = CGRect(x: 334, y: 64, width: 48, height: 48)

    /// It starts on the list's buttons and ends exactly on the workspace's circle, so neither
    /// end jumps when the real buttons take over.
    @Test func startsOnTheListButtonAndEndsOnTheCircle() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: false)
        #expect(math.shape(at: 0).frame == group)
        #expect(math.shape(at: 1).frame == tabs)
        #expect(math.shape(at: 1).glass == 1)
        #expect(math.shape(at: 1).glyph == 1)
        #expect(math.shape(at: 1).blur == 0)
        // Out of range (an overshooting read of the page) stays at the ends.
        #expect(math.shape(at: 1.2) == math.shape(at: 1))
        #expect(math.shape(at: -0.3) == math.shape(at: 0))
    }

    /// The glass shape moves and resizes on one path, every step in the same direction: no
    /// frame jumps back, and the glyph only ever clears.
    @Test func movesSteadily() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: false)
        var last = math.shape(at: 0)
        for step in 1...60 {
            let shape = math.shape(at: CGFloat(step) / 60)
            #expect(shape.frame.width <= last.frame.width)
            #expect(shape.frame.minX >= last.frame.minX)
            #expect(shape.glass >= last.glass)
            #expect(shape.glyph >= last.glyph)
            #expect(shape.blur <= last.blur)
            last = shape
        }
    }

    /// The glass is solid by the middle of the push, before the glyph shows: a blurred glyph
    /// never floats on nothing.
    @Test func glassLeadsTheGlyph() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: false)
        let half = math.shape(at: 0.5)
        #expect(half.glass == 1)
        #expect(half.glyph < 0.5)
        #expect(half.blur > 2)
        #expect(math.shape(at: 0.3).glyph == 0)
    }

    /// With no list button to grow from (another layout), the circle grows in place.
    @Test func growsInPlaceWithoutAListButton() {
        let math = WorkspaceNavMorphMath(from: nil, to: tabs, reduceMotion: false)
        let start = math.shape(at: 0).frame
        #expect(start.midX == tabs.midX)
        #expect(start.midY == tabs.midY)
        #expect(start.width < tabs.width)
        #expect(math.shape(at: 1).frame == tabs)
    }

    /// Reduce Motion: the circle never moves or resizes, it only fades.
    @Test func reduceMotionOnlyFades() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: true)
        for step in 0...10 {
            let shape = math.shape(at: CGFloat(step) / 10)
            #expect(shape.frame == tabs)
            #expect(shape.blur == 0)
        }
        #expect(math.shape(at: 0).glass == 0)
        #expect(math.shape(at: 1).glass == 1)
    }

    /// The list's bar hands its glass to the morph on the same frames: as one fades out the
    /// other fades in, so two bars never stack (the 71cd57df recording: the list's bar stayed up
    /// over the incoming page until the push ended).
    @Test func listBarHandsOverWithoutStacking() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: false)
        #expect(WorkspaceNavMorphMath.listBarOpacity(at: 0, reduceMotion: false) == 1)
        #expect(WorkspaceNavMorphMath.listBarOpacity(at: 0.5, reduceMotion: false) == 0)
        #expect(WorkspaceNavMorphMath.listBarOpacity(at: 1, reduceMotion: false) == 0)
        for step in 0...60 {
            let p = CGFloat(step) / 60
            let total = WorkspaceNavMorphMath.listBarOpacity(at: p, reduceMotion: false) + math.shape(at: p).glass
            #expect(abs(total - 1) < 0.0001, "list bar + morph glass at \(p): \(total)")
        }
    }

    /// Reduce Motion: the list's bar is gone before the workspace's circles start to fade in.
    @Test func reduceMotionFadesOutThenIn() {
        let math = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: true)
        for step in 0...40 {
            let p = CGFloat(step) / 40
            let list = WorkspaceNavMorphMath.listBarOpacity(at: p, reduceMotion: true)
            #expect(list == 0 || math.shape(at: p).glass == 0, "both drawn at \(p)")
        }
    }

    /// The progress is where the probe that rides the transition is: at its start the list, at
    /// its end the workspace, and the back swipe's finger position between them.
    @Test func progressFollowsTheProbe() {
        #expect(WorkspaceNavMorphMath.progress(probeX: 0, span: 1000) == 0)
        #expect(WorkspaceNavMorphMath.progress(probeX: 1000, span: 1000) == 1)
        #expect(WorkspaceNavMorphMath.progress(probeX: 250, span: 1000) == 0.25)
        #expect(WorkspaceNavMorphMath.progress(probeX: -10, span: 1000) == 0)
        #expect(WorkspaceNavMorphMath.progress(probeX: 1200, span: 1000) == 1)
        #expect(WorkspaceNavMorphMath.progress(probeX: 10, span: 0) == 1)
    }

    /// The page's place reads the same progress: off the trailing edge on the list, at 0 on
    /// the workspace.
    @Test func progressFollowsThePage() {
        #expect(WorkspaceNavMorphMath.progress(pageX: 402, width: 402) == 0)
        #expect(WorkspaceNavMorphMath.progress(pageX: 0, width: 402) == 1)
        #expect(WorkspaceNavMorphMath.progress(pageX: 201, width: 402) == 0.5)
        #expect(WorkspaceNavMorphMath.progress(pageX: -12, width: 402) == 1)
        #expect(WorkspaceNavMorphMath.progress(pageX: 10, width: 0) == 1)
    }

    /// A push as the 937676da recording showed it (17 Pro, dark): the morph's progress never
    /// left the list, and the list's bar stayed fully drawn until the push ended. The trace
    /// says the hand-off is missing.
    @Test func traceFlagsTheListBarStayingUp() {
        var stuck = WorkspaceNavMorphTrace(push: true)
        stuck.misses = 30
        stuck.finished = true
        #expect(!stuck.handOffShown)
        #expect(stuck.summary.hasSuffix("handoff=missing"))

        // Progress moved, but the bar's own alpha was put back each frame: still up at 0.8.
        var stomped = WorkspaceNavMorphTrace(push: true)
        for step in 0...20 {
            let p = CGFloat(step) / 20
            stomped.frames.append(.init(progress: p, listBar: 1, source: .probe))
        }
        stomped.finished = true
        #expect(!stomped.handOffShown)
        #expect(stomped.summary.contains("bar@solid=1.00"))
    }

    /// The hand-off as it should show: the bar fades on the frames the glass fades in, and is
    /// gone while the page is still moving. A pop runs it backwards.
    @Test func traceSeesTheHandOff() {
        for push in [true, false] {
            var trace = WorkspaceNavMorphTrace(push: push)
            for step in 0...20 {
                let p = CGFloat(push ? step : 20 - step) / 20
                trace.frames.append(.init(progress: p, listBar: WorkspaceNavMorphMath.listBarOpacity(at: p, reduceMotion: false),
                                          source: .probe))
            }
            trace.finished = true
            #expect(trace.handOffShown, "push \(push)")
            #expect(trace.summary == "\(push ? "push" : "pop") done frames=21 between=19 miss=0 gap=0 src=probe:21 bar@solid=0.00 bar@list=1.00 handoff=ok")
        }
        // Too few frames between the ends (it jumped): not a hand-off anyone saw.
        var jump = WorkspaceNavMorphTrace(push: true)
        jump.frames = [.init(progress: 0, listBar: 1, source: .clock), .init(progress: 0.6, listBar: 0, source: .clock),
                       .init(progress: 1, listBar: 0, source: .clock)]
        #expect(!jump.handOffShown)
        #expect(jump.handOff == .missing)
    }

    /// A cold first open (run2, 32675c62, 17 Pro): no frame for 720 ms, then the page already in.
    /// The bar rode the push in the render server, so it was gone on the frames the app drew: a
    /// stall, not a missing hand-off. The same frames with the bar still up are missing.
    @Test func traceTellsAStallFromAMissingHandOff() {
        var cold = WorkspaceNavMorphTrace(push: true)
        cold.frames = [.init(progress: 0, listBar: 1, source: .probe, at: 720), .init(progress: 0, listBar: 1, source: .probe, at: 813),
                       .init(progress: 0.99, listBar: 0, source: .probe, at: 908), .init(progress: 1, listBar: 0, source: .probe, at: 940)]
        cold.finished = true
        #expect(cold.handOff == .stalled)
        #expect(cold.summary.contains("gap=720"))
        #expect(cold.summary.hasSuffix("handoff=stalled"))
        var stuck = cold
        stuck.frames[2].listBar = 1
        #expect(stuck.handOff == .missing)
    }

    /// The bar's render-server fade follows the push's own curve: fully up at the start, gone
    /// by the time the transition passes the hand-over, and gone at the end, for a spring, a
    /// Bézier and the morph's clock.
    @Test func listBarFadeFollowsTheTransitionsCurve() {
        let curves: [WorkspaceNavMorphCurve] = [
            .spring(mass: 3, stiffness: 1000, damping: 500, initialVelocity: 0),
            .spring(mass: 1, stiffness: 300, damping: 30, initialVelocity: 0),
            .bezier(c1: CGPoint(x: 0.25, y: 0.1), c2: CGPoint(x: 0.25, y: 1)),
            .clock,
        ]
        for curve in curves {
            #expect(abs(curve.progress(at: 0, duration: 0.5)) < 0.001, "\(curve)")
            let frames = WorkspaceNavMorphMath.listBarFade(curve: curve, duration: 0.5, reduceMotion: false)
            #expect(frames.first?.time == 0 && frames.last?.time == 1)
            #expect((frames.first?.opacity ?? 0) > 0.999, "\(curve)")
            for frame in frames {
                let progress = curve.progress(at: frame.time * 0.5, duration: 0.5)
                if progress >= 0.4 { #expect(frame.opacity < 0.05, "\(curve) at \(frame.time)") }
            }
        }
        // The fade leads the push by two frames (it showed a frame or two behind: run3's warm push
        // had the bar at 0.46 at p 0.31 and 0.06 at p 0.52): each key frame after the first is the
        // bar at the curve's progress two frames later. Drawn a frame late, it is still gone on
        // every frame the morph's glass is solid.
        let frame60 = 1.0 / 60
        let ease = WorkspaceNavMorphCurve.bezier(c1: CGPoint(x: 0.25, y: 0.1), c2: CGPoint(x: 0.25, y: 1))
        let lead = WorkspaceNavMorphMath.listBarLead
        #expect(abs(lead - 2 * frame60) < 0.0001)
        let led = WorkspaceNavMorphMath.listBarFade(curve: ease, duration: 0.35, reduceMotion: false)
        #expect(led.first?.opacity == 1)
        for key in led.dropFirst() {
            let at = key.time * 0.35
            let ahead = ease.progress(at: at + lead, duration: 0.35)
            #expect(abs(key.opacity - WorkspaceNavMorphMath.listBarOpacity(at: CGFloat(ahead), reduceMotion: false)) < 0.0001)
            #expect(key.opacity <= WorkspaceNavMorphMath.listBarOpacity(at: CGFloat(ease.progress(at: at, duration: 0.35)), reduceMotion: false) + 0.0001)
            let glassLate = WorkspaceNavMorphMath(from: group, to: tabs, reduceMotion: false)
                .shape(at: CGFloat(ease.progress(at: at + frame60, duration: 0.35))).glass
            if glassLate >= 0.999 { #expect(key.opacity < 0.001, "drawn a frame late at \(key.time): bar \(key.opacity) over solid glass") }
        }
        // A critically damped spring at its own time constant: 1 - 2/e.
        let critical = WorkspaceNavMorphCurve.spring(mass: 1, stiffness: 100, damping: 20, initialVelocity: 0)
        #expect(abs(critical.progress(at: 0.1, duration: 1) - (1 - 2 / M_E)) < 0.0001)
        // The Bézier at its ends and the linear one halfway.
        #expect(abs(WorkspaceNavMorphCurve.bezier(c1: .zero, c2: CGPoint(x: 1, y: 1)).progress(at: 0.25, duration: 0.5) - 0.5) < 0.001)
        #expect(abs(WorkspaceNavMorphCurve.bezier(c1: CGPoint(x: 0.4, y: 0), c2: CGPoint(x: 0.2, y: 1)).progress(at: 1, duration: 0.5) - 1) < 0.001)
    }
}
#endif
