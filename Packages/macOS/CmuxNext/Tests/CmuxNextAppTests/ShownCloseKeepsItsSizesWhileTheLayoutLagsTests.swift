import Foundation
import Testing
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextLayout

/// A pane close shows the even sizes it leaves in the key's frame, and with atomic close sizing the daemon's tree is
/// trusted to hold the same sizes when the pane leaves it. The daemon sends a close as two events, though
/// (`pane-closed`, then `layout-changed`), and the store shows what has arrived at each frame: between the two the
/// screen maps to its old sizes without the pane. On a built app the closed pane's neighbour then held all of its
/// space until the layout came, and the column evened in a second motion (1 of 66 closes on a base build, 1 of 104 on
/// a later one; about 100 ms each). The mapping now names such a screen (`LayoutMapping.Result.lagging`) and a shown
/// close keeps its sizes over it; the screen's layout ends that, whatever sizes it has.
@MainActor @Suite struct ShownCloseKeepsItsSizesWhileTheLayoutLagsTests {
    private static func screen(_ root: SplitNode) -> [LayoutScreen] {
        [LayoutScreen(id: "scr", name: "scr", layout: .splits(root))]
    }

    /// a | (b | (c | d)), even: s1 at 1/4, s2 at 1/3, s3 at 1/2.
    private static var four: SplitNode {
        .split("s1", axis: .horizontal, ratio: 0.25, a: .leaf("a"), b: .split(
            "s2", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("b"),
            b: .split("s3", axis: .horizontal, ratio: 0.5, a: .leaf("c"), b: .leaf("d"))))
    }

    /// a | (b | c), with s1 at `outer` (even at 1/3) and s2 at 1/2.
    private static func three(_ outer: Double = 1.0 / 3.0) -> SplitNode {
        .split("s1", axis: .horizontal, ratio: outer, a: .leaf("a"),
               b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("c")))
    }

    /// a | b, with s1 at `ratio` (even at 1/2). At 1/3 it is what `three()` maps to between the two events of c's close.
    private static func two(_ ratio: Double) -> SplitNode {
        .split("s1", axis: .horizontal, ratio: ratio, a: .leaf("a"), b: .leaf("b"))
    }

    private static func model(_ root: SplitNode) -> LayoutModel {
        let model = LayoutModel(screens: screen(root), activeScreenID: "scr", focusedPane: "a")
        model.splitSizingOverride = .even
        model.atomicCloseSizing = true
        return model
    }

    /// The shown ratio of the screen's outer split.
    private static func outer(_ model: LayoutModel) -> Double? {
        guard case let .splits(.split(_, _, ratio, _, _))? = model.screens.first?.layout else { return nil }
        return ratio
    }

    private static func panes(_ model: LayoutModel) -> [String] {
        model.screens.first?.layout.panes.map(\.rawValue) ?? []
    }

    private static func near(_ value: Double?, _ want: Double) -> Bool {
        guard let value else { return false }
        return abs(value - want) < 1e-6
    }

    @Test func aShownCloseKeepsItsSizesOverATreeWhoseLayoutHasNotArrived() throws {
        let model = Self.model(Self.three())
        var sent = 0
        model.intentHandler = { _ in sent += 1 }
        _ = try #require(model.showPaneClose("c"))
        try #require(Self.near(Self.outer(model), 0.5), "the premise: the key's frame shows the even sizes the close leaves")

        model.apply(screens: Self.screen(Self.two(1.0 / 3.0)), lagging: ["scr"])
        #expect(Self.panes(model) == ["a", "b"])
        #expect(Self.near(Self.outer(model), 0.5), "the closed pane's neighbour took all of its space: the old sizes showed without the pane")

        // Any other change of the store while the layout is on its way maps the same tree again.
        model.apply(screens: Self.screen(Self.two(1.0 / 3.0)), lagging: ["scr"])
        #expect(Self.near(Self.outer(model), 0.5), "the kept sizes did not outlast a second look at the same tree")

        model.apply(screens: Self.screen(Self.two(0.5)))
        #expect(Self.near(Self.outer(model), 0.5))
        #expect(model.landedCloseSizes.isEmpty, "the screen's layout is here and sizes are still kept over it")
        #expect(sent == 0, "atomic close sizing sends no size: the daemon sized the close in its own commit")
    }

    /// Two closes in a row, the second key before the first close's answer: from the second key's frame on the panes
    /// never go back to another size, whichever part of which answer arrives.
    @Test func aSecondClosesSizesStayThroughBothAnswersArrivingInTwoStepsEach() throws {
        let model = Self.model(Self.four)
        _ = try #require(model.showPaneClose("d"))
        _ = try #require(model.showPaneClose("c"))
        try #require(Self.panes(model) == ["a", "b"], "the premise: both closed panes are out at the second key")
        try #require(Self.near(Self.outer(model), 0.5), "the premise: the second key's frame shows the two panes left at even sizes")

        // d's removal, its layout not yet: a | (b | c) at the old 1/4 and 1/3.
        let dOutOldSizes: SplitNode = .split("s1", axis: .horizontal, ratio: 0.25, a: .leaf("a"),
                                             b: .split("s2", axis: .horizontal, ratio: 1.0 / 3.0, a: .leaf("b"), b: .leaf("c")))
        model.apply(screens: Self.screen(dOutOldSizes), lagging: ["scr"])
        #expect(Self.panes(model) == ["a", "b"])
        #expect(Self.near(Self.outer(model), 0.5), "the first close's removal changed the sizes the second key showed")

        // d's layout: even thirds.
        model.apply(screens: Self.screen(Self.three()))
        #expect(Self.panes(model) == ["a", "b"])
        #expect(Self.near(Self.outer(model), 0.5), "the first close's layout changed the sizes the second key showed")

        // c's removal, its layout not yet: a | b at the 1/3 of three panes.
        model.apply(screens: Self.screen(Self.two(1.0 / 3.0)), lagging: ["scr"])
        #expect(Self.panes(model) == ["a", "b"])
        #expect(Self.near(Self.outer(model), 0.5), "the second close's removal showed the first close's sizes again")

        // c's layout: even halves.
        model.apply(screens: Self.screen(Self.two(0.5)))
        #expect(Self.near(Self.outer(model), 0.5))
        #expect(model.landedCloseSizes.isEmpty)
    }

    /// What the close kept ends with the screen's layout: the daemon's sizes show then, the ones it chose or, from a
    /// daemon that sized nothing, the old ones. The app never goes on showing sizes the daemon does not hold.
    @Test func theScreensLayoutEndsWhatTheCloseKeptWhateverSizesItHas() throws {
        let chosen = Self.model(Self.three())
        _ = try #require(chosen.showPaneClose("c"))
        chosen.apply(screens: Self.screen(Self.two(1.0 / 3.0)), lagging: ["scr"])
        chosen.apply(screens: Self.screen(Self.two(0.4)))
        #expect(Self.near(Self.outer(chosen), 0.4), "the daemon's own sizes did not win once its layout arrived")
        #expect(chosen.landedCloseSizes.isEmpty)

        let unsized = Self.model(Self.three())
        _ = try #require(unsized.showPaneClose("c"))
        unsized.apply(screens: Self.screen(Self.two(1.0 / 3.0)), lagging: ["scr"])
        try #require(Self.near(Self.outer(unsized), 0.5))
        unsized.apply(screens: Self.screen(Self.two(1.0 / 3.0)))
        #expect(Self.near(Self.outer(unsized), 1.0 / 3.0), "the app kept showing sizes the daemon does not hold")
        #expect(unsized.landedCloseSizes.isEmpty)
    }

    /// A tree that is not lagging is the daemon's answer at once, as before: nothing is kept over it.
    @Test func aTreeThatIsNotLaggingShowsTheDaemonsSizesAtOnce() throws {
        let model = Self.model(Self.three())
        _ = try #require(model.showPaneClose("c"))
        model.apply(screens: Self.screen(Self.two(0.4)))
        #expect(Self.near(Self.outer(model), 0.4))
        #expect(model.landedCloseSizes.isEmpty)
    }

    /// The lag can end on a tree that maps the same (a daemon that sized nothing): the app lays out again then, or the
    /// kept sizes would stay.
    @Test func aScreenWhoseLayoutCaughtUpLaysOutAgainEvenWhenItsTreeMapsTheSame() {
        var applied = LayoutAppliedTree()
        var result = LayoutMapping.Result(screens: Self.screen(Self.two(1.0 / 3.0)), handles: LayoutHandleMap(), lagging: ["scr"])
        let first = applied.update(result, edgeDocks: false, rows: false)
        let again = applied.update(result, edgeDocks: false, rows: false)
        result.lagging = []
        let caughtUp = applied.update(result, edgeDocks: false, rows: false)
        #expect(first)
        #expect(!again, "an equal mapping laid out again")
        #expect(caughtUp, "the same tree with its layout arrived did not lay out again")
    }

    /// The same through the store and the mapping: the first of a close's two events alone in its batch.
    @Test func theStoreBetweenAClosesTwoEventsMapsToALaggingScreenAndTheCloseKeepsItsSizes() throws {
        let a = CmuxNextDaemon.PaneID(rawValue: 1), b = CmuxNextDaemon.PaneID(rawValue: 2), c = CmuxNextDaemon.PaneID(rawValue: 3)
        let workspace = WorkspaceHandle(rawValue: 1), screen = CmuxNextDaemon.ScreenID(rawValue: 1)
        let outerSplit = CmuxNextDaemon.SplitID(rawValue: 5), innerSplit = CmuxNextDaemon.SplitID(rawValue: 6)
        let key = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000078")
        let inner: LayoutNode = .split(id: innerSplit, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(b), b: .leaf(c))
        let before: LayoutNode = .split(id: outerSplit, resourceID: nil, direction: .right, ratio: 1.0 / 3.0, a: .leaf(a), b: inner)
        let after: LayoutNode = .split(id: outerSplit, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(a), b: .leaf(b))
        let panes = [a, b, c].map { PaneSnapshot(id: $0, tabs: [TabSnapshot(surface: SurfaceID(rawValue: $0.rawValue))]) }

        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: workspace, key: key, name: "w", screens: [
                ScreenSnapshot(id: screen, active: true, activePane: a, zoomedPane: nil, layout: before, panes: panes),
            ]),
        ]))
        let records = try #require(store.workspace(id: key.rawValue))
        let whole = LayoutMapping.shared.map(records)
        let shownScreen = try #require(whole.screens.first)
        let closing = try #require(shownScreen.layout.panes.last)
        try #require(shownScreen.layout.panes.count == 3 && whole.lagging.isEmpty, "the premise: three panes, the layout names only them")

        let model = LayoutModel(screens: whole.screens, activeScreenID: shownScreen.id, focusedPane: shownScreen.layout.panes.first)
        model.splitSizingOverride = .even
        model.atomicCloseSizing = true
        _ = try #require(model.showPaneClose(closing))
        try #require(Self.near(Self.outer(model), 0.5), "the premise: the key's frame shows the even sizes the close leaves")

        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .paneClosed(PaneDelta(
            workspace: workspace, screen: screen, pane: c, index: nil, entity: PaneSnapshot(id: c, tabs: []), clientTransactionID: nil)))])
        let between = LayoutMapping.shared.map(records)
        try #require(between.screens.first?.layout.panes.count == 2, "the premise: the closed pane is out of the mapped tree")
        #expect(between.lagging == [shownScreen.id], "the screen's layout record still names the closed pane and the mapping does not say so")
        model.apply(screens: between.screens, lagging: between.lagging)
        #expect(Self.near(Self.outer(model), 0.5), "between the close's two events the closed pane's neighbour took all of its space")

        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 2, event: .layoutChanged(
            screen: screen, layout: ScreenLayoutDelta(activePane: a, layout: after), transaction: nil))])
        let landed = LayoutMapping.shared.map(records)
        #expect(landed.lagging.isEmpty, "the layout arrived and the screen still counts as lagging")
        model.apply(screens: landed.screens, lagging: landed.lagging)
        #expect(Self.near(Self.outer(model), 0.5))
        #expect(model.landedCloseSizes.isEmpty)
    }
}
