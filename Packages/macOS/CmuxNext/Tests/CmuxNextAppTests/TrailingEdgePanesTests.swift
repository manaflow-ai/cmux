@testable import CmuxNextLayout
import Testing

/// Leo 2026-12-09, on the room between + and the top right buttons: "i think we can just only do that for the rightmost
/// pane". The split tree says which panes touch the screen's trailing edge; only their top-row strips keep the drag room.
@Suite struct TrailingEdgePanesTests {
    @Test func onePaneTouches() {
        #expect(ScreenLayout.splits(.leaf("a")).trailingEdgePanes == ["a"])
    }

    @Test func sideBySideOnlyTheRightOne() {
        let layout = ScreenLayout.splits(.split("s", axis: .horizontal, ratio: 0.5, a: .leaf("left"), b: .leaf("right")))
        #expect(layout.trailingEdgePanes == ["right"])
    }

    @Test func stackedBothTouch() {
        let layout = ScreenLayout.splits(.split("s", axis: .vertical, ratio: 0.5, a: .leaf("top"), b: .leaf("bottom")))
        #expect(layout.trailingEdgePanes == ["top", "bottom"])
    }

    @Test func threeColumnsOnlyTheLast() {
        let split = ScreenLayout.splits(.split("s1", axis: .horizontal, ratio: 0.33, a: .leaf("a"),
                                              b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("c"))))
        #expect(split.trailingEdgePanes == ["c"])
        let columns = ScreenLayout.columns([LayoutColumn(id: "c1", root: .leaf("a")), LayoutColumn(id: "c2", root: .leaf("b")),
                                            LayoutColumn(id: "c3", root: .split("x", axis: .vertical, ratio: 0.5, a: .leaf("c"), b: .leaf("d")))])
        #expect(columns.trailingEdgePanes == ["c", "d"])
    }

    @Test func rightColumnOfAStackKeepsItsRightPane() {
        let layout = ScreenLayout.splits(.split("s", axis: .vertical, ratio: 0.5,
                                               a: .split("t", axis: .horizontal, ratio: 0.5, a: .leaf("tl"), b: .leaf("tr")), b: .leaf("bottom")))
        #expect(layout.trailingEdgePanes == ["tr", "bottom"])
    }

    /// A zoom shows its pane alone (`LayoutMapping`: `.splits(.leaf(zoomed))`): it touches the edge though it is a left pane.
    @Test func zoomedPaneTouches() {
        let screen = LayoutScreen(id: "s", name: "", layout: .splits(.leaf("left")), zoomed: true)
        #expect(screen.layout.trailingEdgePanes == ["left"])
    }
}
