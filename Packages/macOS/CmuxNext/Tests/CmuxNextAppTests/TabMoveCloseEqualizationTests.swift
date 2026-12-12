import Foundation
import Testing
@testable import CmuxNextLayout

/// A pane emptied by a tab move (drag a pane's last tab into another pane) leaves an even chain
/// (https://github.com/manaflow-ai/cmux/issues/77094). `move-tab` carries no `close_sizing`, so an
/// atomic-close daemon drops the pane without sizing; the client sizes that landing itself, while a
/// close whose command carries `close_sizing` still sends nothing.
@MainActor
struct TabMoveCloseEqualizationTests {
    /// `a | b | c` (or stacked), each a third: `s1` holds `a` and the `s2` run of the rest.
    private static func evenThirds(axis: CmuxNextLayout.SplitAxis = .horizontal, atomicClose: Bool) -> LayoutModel {
        let tree: SplitNode = .split(
            "s1", axis: axis, ratio: 1.0 / 3.0,
            a: .leaf("a"),
            b: .split("s2", axis: axis, ratio: 0.5, a: .leaf("b"), b: .leaf("c"))
        )
        return model(tree, atomicClose: atomicClose)
    }

    private static func model(_ tree: SplitNode, atomicClose: Bool) -> LayoutModel {
        let model = LayoutModel(
            screens: [LayoutScreen(id: "scr", name: "scr", layout: .splits(tree))],
            activeScreenID: "scr",
            focusedPane: "a"
        )
        model.splitSizingOverride = .even
        model.atomicCloseSizing = atomicClose
        return model
    }

    private static func screen(_ tree: SplitNode) -> [LayoutScreen] {
        [LayoutScreen(id: "scr", name: "scr", layout: .splits(tree))]
    }

    private static func ratios(_ intents: [LayoutIntent]) -> [String: Double] {
        Dictionary(intents.flatMap(\.endedRatioChanges).map { ($0.0.rawValue, $0.1) }, uniquingKeysWith: { $1 })
    }

    private static func shownRatio(_ split: CmuxNextLayout.SplitID, in model: LayoutModel) -> Double? {
        model.screens.first?.layout.ratio(of: split)
    }

    /// The issue's case: three even panes, the rightmost pane's tab dragged into the leftmost. The
    /// daemon's tree keeps `s1` at a third; the client sends 0.5 and shows it in the same turn.
    @Test(arguments: [CmuxNextLayout.SplitAxis.horizontal, .vertical])
    func rightmostMergedIntoLeftmostEqualizesToHalves(axis: CmuxNextLayout.SplitAxis) throws {
        let model = Self.evenThirds(axis: axis, atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c", sizedByDaemon: false))
        #expect(abs((Self.shownRatio("s1", in: model) ?? 0) - 0.5) < 1e-6, "the move shows the even halves at once")

        // The daemon's move drops `c` without sizing.
        model.apply(screens: Self.screen(.split("s1", axis: axis, ratio: 1.0 / 3.0, a: .leaf("a"), b: .leaf("b"))))

        #expect(intents.count == 1, "one fenced sizing batch for the move's landing")
        let sent = Self.ratios(intents)
        #expect(sent.count == 1)
        #expect(abs((sent["s1"] ?? 0) - 0.5) < 1e-6)
        #expect(abs((Self.shownRatio("s1", in: model) ?? 0) - 0.5) < 1e-6, "no frame falls back to 33/66")
    }

    /// The middle pane moved out leaves `a | c` even too.
    @Test func middlePaneMovedOutEqualizes() throws {
        let model = Self.evenThirds(atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("b", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split("s1", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("a"), b: .leaf("c"))))

        let sent = Self.ratios(intents)
        #expect(abs((sent["s1"] ?? 0) - 0.5) < 1e-6)
    }

    /// Four even panes, the last moved out: the run of three takes thirds again.
    @Test func fourToThreeEqualizesTheWholeRun() throws {
        let tree: SplitNode = .split(
            "s1", axis: .horizontal, ratio: 0.25,
            a: .leaf("a"),
            b: .split("s2", axis: .horizontal, ratio: 1.0 / 3.0,
                      a: .leaf("b"),
                      b: .split("s3", axis: .horizontal, ratio: 0.5, a: .leaf("c"), b: .leaf("d")))
        )
        let model = Self.model(tree, atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("d", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split(
            "s1", axis: .horizontal, ratio: 0.25,
            a: .leaf("a"),
            b: .split("s2", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("b"), b: .leaf("c"))
        )))

        let sent = Self.ratios(intents)
        #expect(abs((sent["s1"] ?? 0) - 1.0 / 3.0) < 1e-6)
        #expect(abs((sent["s2"] ?? 0) - 0.5) < 1e-6)
        #expect(intents.count == 1, "one batch for the screen")
    }

    /// A run across the other axis keeps its sizes: only the moved pane's same-axis chain changes.
    @Test func otherAxisRunKeepsItsRatios() throws {
        // (a | b | c) stacked over d at 0.7.
        let tree: SplitNode = .split(
            "v", axis: .vertical, ratio: 0.7,
            a: .split("s1", axis: .horizontal, ratio: 1.0 / 3.0,
                      a: .leaf("a"),
                      b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("c"))),
            b: .leaf("d")
        )
        let model = Self.model(tree, atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split(
            "v", axis: .vertical, ratio: 0.7,
            a: .split("s1", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("a"), b: .leaf("b")),
            b: .leaf("d")
        )))

        let sent = Self.ratios(intents)
        #expect(abs((sent["s1"] ?? 0) - 0.5) < 1e-6)
        #expect(sent["v"] == nil, "the vertical split is not part of the closed pane's chain")
    }

    /// A close whose command carries `close_sizing` (Close Pane, ⌘W on the last tab): the atomic daemon
    /// sized it in its commit, and the client sends nothing.
    @Test func closeCommandLandingSendsNothingOnAtomicDaemon() throws {
        let model = Self.evenThirds(atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c"))
        model.apply(screens: Self.screen(.split("s1", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: .leaf("b"))))

        #expect(intents.isEmpty)
    }

    /// The daemon already answered even (a future daemon that sizes moves): nothing is sent twice.
    @Test func moveLandingAlreadyEvenSendsNothing() throws {
        let model = Self.evenThirds(atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split("s1", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: .leaf("b"))))

        #expect(intents.isEmpty)
    }

    /// Without atomic close sizing the landed close's sizes go out once, through the landed-sizes flush.
    @Test func legacyDaemonSizesTheMoveOnce() throws {
        let model = Self.evenThirds(atomicClose: false)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split("s1", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("a"), b: .leaf("b"))))

        #expect(intents.count == 1)
        #expect(abs((Self.ratios(intents)["s1"] ?? 0) - 0.5) < 1e-6)
    }

    /// A handed-off close takes the flag of the close that adopts it.
    @Test func handedOffCloseTakesTheAdoptingFlag() throws {
        let model = Self.evenThirds(atomicClose: true)
        var intents: [LayoutIntent] = []
        model.intentHandler = { intents.append($0) }

        _ = try #require(model.showPaneClose("c"))
        model.handOffPaneClose("c")
        _ = try #require(model.showPaneClose("c", sizedByDaemon: false))
        model.apply(screens: Self.screen(.split("s1", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("a"), b: .leaf("b"))))

        #expect(abs((Self.ratios(intents)["s1"] ?? 0) - 0.5) < 1e-6)
    }
}
