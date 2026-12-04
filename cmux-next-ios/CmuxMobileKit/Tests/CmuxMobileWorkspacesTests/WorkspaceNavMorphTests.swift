#if os(iOS)
import CmuxMobileWorkspaces
import CoreGraphics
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
}
#endif
