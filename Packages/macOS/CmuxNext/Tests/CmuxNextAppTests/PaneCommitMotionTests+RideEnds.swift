import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

/// `PaneCommitMotionTests`: the content of each pane that a split, a close or a zoom moves hears the move begin in the
/// frame that shows the change and end in the frame that ends the motion, one time each (``PaneCommitMotionRiding``).
///
/// A terminal keeps its last whole picture between the two: its program gets the new grid while the pane moves, and a
/// program that clears its screen at a new grid and repaints it later showed the terminal empty near a zoom's end
/// (Aziz, 2026-12-01: "the terminal disappears briefly towards the end of the full screen transition ... should keep
/// terminal alive until the very end of the transition"). Panes that do not move (a zoom's covered panes) hear nothing.
extension PaneCommitMotionTests {
    /// What the content of `pane` heard since its rides were last forgotten; "no content" for a pane with none.
    static func heard(_ harness: Commit.Harness, _ pane: PaneID) -> [String] {
        harness.provider.contents[pane]?.rideLog ?? ["no content"]
    }

    /// Forgets what the contents of `harness` heard so far.
    static func forgetRides(_ harness: Commit.Harness) {
        for content in harness.provider.contents.values { content.rideLog = [] }
    }

    /// A zoom: the pane that zooms hears its move begin in the frame that shows the zoom and end once at the motion's
    /// end; the panes it covers hear nothing. It alone is told that its move is a zoom, just before the begin (a
    /// terminal may keep its picture for a program's repaint over a zoom only); the unzoom after it is not, and a
    /// split's and a close's panes hear `["begin"]` alone (the next test).
    @Test func aZoomsPaneHearsItsMoveBeginAndEndOnce() throws {
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false)
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        Self.forgetRides(harness)
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        try #require(Self.inFlight(screen), "SETUP: the zoom showed in one frame")
        #expect(Self.heard(harness, "p4") == ["zoom", "begin"], "the pane that zooms heard \(Self.heard(harness, "p4")) in the zoom's frame")
        _ = Self.toTheEnd(harness, screen)
        #expect(Self.heard(harness, "p4") == ["zoom", "begin", "end"], "the pane that zoomed heard \(Self.heard(harness, "p4")) by the motion's end")
        for covered: PaneID in ["p1", "p2", "p3"] {
            do {
                let heard = Self.heard(harness, covered)
                #expect(heard.isEmpty, "\(covered), which the zoom covered, heard \(heard)")
            }
        }
        // The unzoom: no pane is told of a zoom (its giver is under its last picture until the motion's end).
        Self.forgetRides(harness)
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        _ = Self.toTheEnd(harness, screen)
        for pane: PaneID in ["p1", "p2", "p3", "p4"] {
            do {
                let heard = Self.heard(harness, pane)
                #expect(!heard.contains("zoom"), "\(pane) was told of a zoom by the unzoom: \(heard)")
            }
        }
    }

    /// A split: the pane that gives room and the pane that comes each hear one begin and one end, also when a second
    /// act comes while they move, a close of the pane that came (each begin gets its one end at the last motion's end).
    @Test func aSplitsPanesHearOneBeginAndOneEndThroughASecondAct() throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: Self.split.name, holds: false))
        let harness = Commit.Harness(before, focused: Commit.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        Self.forgetRides(harness)
        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        try #require(Self.inFlight(screen), "SETUP: the split showed in one frame")
        do {
            let heard = Self.heard(harness, Commit.left)
            #expect(heard == ["begin"], "the pane that gives room heard \(heard)")
        }
        do {
            let heard = Self.heard(harness, Commit.added)
            #expect(heard == ["begin"], "the pane that comes heard \(heard)")
        }
        // A second act in the motion: the pane that came closes, and the pane that gave room grows back.
        harness.model.apply(screens: before)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        try #require(Self.inFlight(screen), "SETUP: the close in the split's motion showed in one frame")
        do {
            let heard = Self.heard(harness, Commit.left)
            #expect(heard == ["begin"], "the second act began the pane that gives room again, or ended it early: \(heard)")
        }
        do {
            let heard = Self.heard(harness, Commit.added)
            #expect(heard == ["begin"], "the pane that came heard \(heard) when it closed in the motion")
        }
        _ = Self.toTheEnd(harness, screen)
        do {
            let heard = Self.heard(harness, Commit.left)
            #expect(heard == ["begin", "end"], "the pane that gave room heard \(heard)")
        }
        do {
            let heard = Self.heard(harness, Commit.added)
            #expect(heard == ["begin", "end"], "the pane that came heard \(heard)")
        }
    }
}
