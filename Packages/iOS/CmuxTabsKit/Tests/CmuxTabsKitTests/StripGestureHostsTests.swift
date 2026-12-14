@testable import CmuxTabsKit
import Testing

/// A strip gesture whose view leaves before it ends: what it left set ends with it
/// (`StripGestureHosts`). Each test walks the screen through the sequence a person can make, one
/// step at a time, as the tabs screen sees it: the zoom phase, whether the address field is open,
/// the quick slide's phase and whether the strip's finger is moving the page.
struct StripGestureHostsTests {
    private struct Step {
        var zoom: TabZoomState.Phase
        var editing = false
        var phase: QuickSlidePhase = .idle
        var stripDragging = false
        /// What the screen must end at this step.
        var expected = StripGestureHosts.Stranded()
    }

    /// Runs `steps` in order, as the tabs screen sees them with the dock quick slide on.
    private func walk(_ steps: [Step], sourceLocation: SourceLocation = #_sourceLocation) {
        for (i, step) in steps.enumerated() {
            let hosts = StripGestureHosts(zoom: step.zoom, showsStrip: true, quickSlide: true, editing: step.editing)
            let stranded = hosts.stranded(quickSlide: step.phase, stripDragging: step.stripDragging)
            #expect(stranded == step.expected, "step \(i): \(step.zoom), \(step.phase), dragging \(step.stripDragging)",
                    sourceLocation: sourceLocation)
        }
    }

    /// One finger holds the strip until the dock opens, a second taps Tabs, and the first lifts
    /// while the zoom runs: the strip hands the landing to a layer the zoom took away, and nothing
    /// else ends it. The dock stayed open over the page when it came back, and every terminal
    /// stayed covered (no size claim) until the next hold.
    @Test func aDockLetGoWhileTheGridOpensIsClosed() {
        walk([
            Step(zoom: .page, phase: .docking),
            // The zoom took the layer; the strip is still there, and its lift still comes.
            Step(zoom: .animating, phase: .docking),
            // The lift: a landing with no layer to run it.
            Step(zoom: .animating, phase: .landing, expected: .init(quickSlide: true)),
        ])
    }

    /// The same with a pinch instead of the Tabs button.
    @Test func aDockLetGoDuringAPinchIsClosed() {
        walk([
            Step(zoom: .page, phase: .docking),
            Step(zoom: .interactive, phase: .docking),
            Step(zoom: .interactive, phase: .landing, expected: .init(quickSlide: true)),
        ])
    }

    /// The finger still holds the dock when the grid settles: the toolbar goes, and the strip's
    /// lift and cancel go with it.
    @Test func aDockStillHeldWhenTheGridSettlesIsClosed() {
        walk([
            Step(zoom: .page, phase: .docking),
            Step(zoom: .animating, phase: .docking),
            Step(zoom: .overview, phase: .docking, expected: .init(quickSlide: true)),
        ])
    }

    /// One finger drags the strip (the page follows it), a second taps Tabs, and the first is still
    /// down when the grid settles: the strip's release never comes, and the swipe it started kept
    /// every page from taking input and claiming its terminal's size.
    @Test func aStripDragTheGridInterruptsEndsWithTheStrip() {
        walk([
            Step(zoom: .page, stripDragging: true),
            // Through the zoom the strip is still there: its own release still ends the drag.
            Step(zoom: .animating, stripDragging: true),
            Step(zoom: .overview, stripDragging: true, expected: .init(stripDrag: true)),
        ])
    }

    /// The address field takes the bar: the strip and the layer both go.
    @Test func theAddressFieldTakingTheBarEndsWhatTheStripStarted() {
        walk([
            Step(zoom: .page, phase: .docking, stripDragging: true),
            Step(zoom: .page, editing: true, phase: .docking, stripDragging: true,
                 expected: .init(quickSlide: true, stripDrag: true)),
        ])
    }

    /// The rail and the drawer left open for taps are the layer's: the grid ends them.
    @Test func theLayersOwnPhasesEndWithTheLayer() {
        for phase in [QuickSlidePhase.railing, .dropOpen, .landing] {
            walk([
                Step(zoom: .page, phase: phase),
                Step(zoom: .animating, phase: phase, expected: .init(quickSlide: true)),
            ])
        }
    }

    /// On the settled page both views are there: nothing is ever stranded, whatever runs.
    @Test func onTheSettledPageNothingIsStranded() {
        walk(QuickSlidePhase.allCases.flatMap { phase in
            [Step(zoom: .page, phase: phase), Step(zoom: .page, phase: phase, stripDragging: true)]
        })
    }

    /// Idle on the grid: nothing to end.
    @Test func nothingOpenIsNothingToEnd() {
        walk([Step(zoom: .animating), Step(zoom: .overview), Step(zoom: .page, editing: true)])
    }

    /// The strip's gestures end the phases they start; the layer ends the rest.
    @Test func eachPhaseIsEndedByTheViewThatRunsIt() {
        #expect(QuickSlidePhase.idle.endedBy == nil)
        for phase in [QuickSlidePhase.scrubbing, .dropping, .flinging, .docking] { #expect(phase.endedBy == .strip) }
        for phase in [QuickSlidePhase.railing, .dropOpen, .landing] { #expect(phase.endedBy == .quickSlideLayer) }
    }

    /// Where the tabs screen mounts the two views.
    @Test func theStripStaysThroughAZoomAndTheLayerOnlyOnThePage() {
        let page = StripGestureHosts(zoom: .page, showsStrip: true, quickSlide: true, editing: false)
        #expect(page == StripGestureHosts(strip: true, quickSlideLayer: true))
        for zoom in [TabZoomState.Phase.animating, .interactive] {
            #expect(StripGestureHosts(zoom: zoom, showsStrip: true, quickSlide: true, editing: false)
                    == StripGestureHosts(strip: true, quickSlideLayer: false))
        }
        #expect(StripGestureHosts(zoom: .overview, showsStrip: true, quickSlide: true, editing: false)
                == StripGestureHosts(strip: false, quickSlideLayer: false))
        // No quick slide: the strip alone.
        #expect(StripGestureHosts(zoom: .page, showsStrip: true, quickSlide: false, editing: false)
                == StripGestureHosts(strip: true, quickSlideLayer: false))
        // The address bar instead of the strip: neither.
        #expect(StripGestureHosts(zoom: .page, showsStrip: false, quickSlide: true, editing: false)
                == StripGestureHosts(strip: false, quickSlideLayer: false))
    }

    /// The strip's index trails the screen's entries by a render: a release on a tab the Mac just
    /// closed goes back to the active tab, and is never dropped with the swipe still open.
    @Test func aReleaseOnATabTheMacJustClosedGoesBackToTheActiveTab() {
        #expect(StripRelease.entry(1, count: 3, active: 0) == 1)
        // The strip had four entries, the Mac closed two as the finger lifted on the last.
        #expect(StripRelease.entry(3, count: 2, active: 0) == 0)
        #expect(StripRelease.entry(-1, count: 2, active: 1) == 1)
        // Nothing to land on: the swipe ends where it is.
        #expect(StripRelease.entry(3, count: 2, active: nil) == nil)
        #expect(StripRelease.entry(0, count: 0, active: nil) == nil)
    }
}
