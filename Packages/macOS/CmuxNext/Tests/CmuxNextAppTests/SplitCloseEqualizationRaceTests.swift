import AppKit
import Foundation
import Testing
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
@testable import CmuxNextLayout

extension LayoutIntent {
    var endedRatioChanges: [(CmuxNextLayout.SplitID, Double)] {
        switch self {
        case let .setSplitRatio(split, ratio, _, .ended): [(split, ratio)]
        case let .setLayoutSizes(values, _): values.compactMap { if case let .ratio(s, r) = $0 { (s, r) } else { nil } }
        default: []
        }
    }

    var endedWidthChanges: [(CmuxNextLayout.ColumnID, Double)] {
        switch self {
        case let .setColumnWidth(column, _, width, _, .ended): [(column, width)]
        case let .setLayoutSizes(values, _): values.compactMap { if case let .width(c, _, w) = $0 { (c, w) } else { nil } }
        default: []
        }
    }
}

/// Client-side state-machine regression suite for split/close equalization races,
/// legacy sizing batching, instant browser-split cancel wakeup, and zoomed covered-pane eviction
/// (`CMUX-2278` / `CMUX-2281`).
@MainActor
struct SplitCloseEqualizationRaceTests {
    private final class TrackingPaneProvider: LayoutPaneContentProvider {
        var released: [CmuxNextLayout.PaneID] = []
        func makeContentView(for pane: CmuxNextLayout.PaneID) -> NSView { NSView(frame: .zero) }
        func releaseContentView(_ view: NSView, for pane: CmuxNextLayout.PaneID) { released.append(pane) }
    }

    private static func threePaneModel(atomicClose: Bool = false) -> LayoutModel {
        let tree: SplitNode = .split(
            "s1", axis: .horizontal, ratio: 0.5,
            a: .leaf("a"),
            b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("c"))
        )
        let model = LayoutModel(
            screens: [LayoutScreen(id: "scr", name: "scr", layout: .splits(tree))],
            activeScreenID: "scr",
            focusedPane: "c"
        )
        model.splitSizingOverride = .even
        model.atomicCloseSizing = atomicClose
        return model
    }

    @Test func supersedeSentRatiosDropsPendingSplitSizingWhilePreservingPointerDrag() {
        let model = Self.threePaneModel()
        _ = model.showSplitSizing([SplitRatioChange(split: "s1", ratio: 1.0 / 3.0)])
        // Live pointer drag on s2 (ended == false, kind == .pointerDrag).
        model.setSplitRatio("s2", ratio: 0.7, transaction: .make(), phase: .changed)

        #expect(model.splitOverrides["s1"]?.kind == .pendingSplitSizing)
        #expect(model.splitOverrides["s1"]?.ended == false)
        #expect(model.splitOverrides["s2"]?.kind == .pointerDrag)
        #expect(model.splitOverrides["s2"]?.ended == false)

        model.supersedeSentRatios(["s1", "s2"])

        #expect(model.splitOverrides["s1"] == nil, "pending split-sizing override must drop even when unended")
        #expect(model.splitOverrides["s2"]?.value == 0.7, "live pointer drag must survive supersede")
    }

    @Test func handOffPaneCloseStillSupersedesPendingSplitSizing() throws {
        let model = Self.threePaneModel()
        _ = try #require(model.showPaneClose("c"))
        model.handOffPaneClose("c")

        // A pending split sizing lands while the close is handed off (TabCloseGuard window).
        _ = model.showSplitSizing([SplitRatioChange(split: "s1", ratio: 0.25)])
        #expect(model.splitOverrides["s1"]?.kind == .pendingSplitSizing)

        // Proceeding close takes the `existing.handedOff` branch and must drop the stale pending split sizing.
        _ = try #require(model.showPaneClose("c"))
        #expect(model.splitOverrides["s1"] == nil)
    }

    @Test func cancelPendingSplitSizingClearsOverridesAndRestoresDaemonRatios() throws {
        let model = Self.threePaneModel()
        _ = model.showSplitSizing([SplitRatioChange(split: "s1", ratio: 1.0 / 3.0)])
        let shownRatio = try #require(model.screens.first?.layout.ratio(of: "s1"))
        #expect(abs(shownRatio - (1.0 / 3.0)) < 1e-6)

        LayoutSizingBatch.cancelPendingSplitSizing(in: model)

        #expect(model.splitOverrides.isEmpty)
        let restored = try #require(model.screens.first?.layout.ratio(of: "s1"))
        #expect(abs(restored - 0.5) < 1e-6)
    }

    @Test func commitSplitSizingEmitsSingleBatchedIntentPerScreenAndTracksEmittingState() throws {
        let model = Self.threePaneModel()
        var captured: [(intent: LayoutIntent, emitting: Bool)] = []
        model.intentHandler = { intent in
            captured.append((intent, LayoutSizingBatch.isEmitting(in: model)))
        }

        let sizing = model.showSplitSizing([
            SplitRatioChange(split: "s1", ratio: 0.25),
            SplitRatioChange(split: "s2", ratio: 1.0 / 3.0),
        ])
        model.commitSplitSizing(sizing)

        #expect(captured.count == 1, "legacy split sizing must emit 1 atomic batch per screen, not N separate RPCs")
        #expect(captured.first?.emitting == true, "ReopenCoordinator gate must see LayoutSizingBatch.isEmitting == true")
        guard case .setLayoutSizes(let values, _) = captured.first?.intent else {
            Issue.record("expected .setLayoutSizes batch intent, got \(String(describing: captured.first?.intent))")
            return
        }
        #expect(values.count == 2)
        #expect(!LayoutSizingBatch.isEmitting(in: model))
    }

    @Test func atomicCloseSizingSkipsShownFlushWhilePreservingExternalCloseFallback() throws {
        // Case A: UI close (`showPaneClose`) on atomic-close daemon: daemon equalizes in-commit (0.5)
        // and client skips `flushLandedCloseSizes`, emitting 0 follow-up intents.
        let atomicModel = Self.threePaneModel(atomicClose: true)
        var atomicIntents: [LayoutIntent] = []
        atomicModel.intentHandler = { atomicIntents.append($0) }
        _ = try #require(atomicModel.showPaneClose("c"))
        let equalizedTwoPane: [LayoutScreen] = [LayoutScreen(
            id: "scr", name: "scr",
            layout: .splits(.split("s1", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: .leaf("b")))
        )]
        atomicModel.apply(screens: equalizedTwoPane)
        #expect(atomicIntents.isEmpty, "shown atomic UI close must emit zero follow-up sizing RPCs")
        #expect(atomicModel.landedCloseSizes.isEmpty)

        // Case B: Un-shown external close (e.g., shell `exit` / `Ctrl+D` not in `paneCloses`,
        // arriving unequalized at 0.33): client fallback still emits 1 fenced equalization batch.
        let externalModel = Self.threePaneModel(atomicClose: true)
        var externalIntents: [(intent: LayoutIntent, emitting: Bool)] = []
        externalModel.intentHandler = { externalIntents.append(($0, LayoutSizingBatch.isEmitting(in: externalModel))) }
        let unequalizedTwoPane: [LayoutScreen] = [LayoutScreen(
            id: "scr", name: "scr",
            layout: .splits(.split("s1", axis: .horizontal, ratio: 0.33, a: .leaf("a"), b: .leaf("b")))
        )]
        externalModel.apply(screens: unequalizedTwoPane)
        #expect(externalIntents.count == 1, "un-shown external close must keep fenced fallback close equalization")
        #expect(externalIntents.first?.emitting == true)
    }

    @Test func pipelinedInteractiveResizeIsUnfencedWhileAutomatedSizingIsFenced() {
        let model = Self.threePaneModel()
        var captured: [(intent: LayoutIntent, automated: Bool)] = []
        model.intentHandler = { captured.append(($0, LayoutSizingBatch.isEmitting(in: model))) }

        // Pipelined interactive user resizes (e.g. key repeat) must NOT set `isEmitting` (so no revision fence).
        for target in [0.40, 0.35, 0.30] {
            model.setSplitRatio("s1", ratio: target, transaction: .make(), phase: .ended)
        }
        #expect(captured.count == 3)
        #expect(captured.allSatisfy { !$0.automated }, "interactive user resizes must not carry revision fences")

        // Automated equalization writes DO set `isEmitting == true` (so they carry expected_layout_revision).
        model.applySplitSizing([SplitRatioChange(split: "s1", ratio: 0.5)])
        #expect(captured.count == 4)
        #expect(captured.last?.automated == true)
    }

    @Test func cancelledCreationSplitSizingRecoversCleanlyForLaterResize() throws {
        let model = Self.threePaneModel()
        _ = model.showSplitSizing([SplitRatioChange(split: "s1", ratio: 1.0 / 3.0)])
        LayoutSizingBatch.cancelPendingSplitSizing(in: model)
        #expect(model.splitOverrides.isEmpty)

        // Subsequent user resize works cleanly with no leftover pendingSplitSizing override.
        model.setSplitRatio("s1", ratio: 0.62, transaction: .make(), phase: .ended)
        let ratio = try #require(model.screens.first?.layout.ratio(of: "s1"))
        #expect(abs(ratio - 0.62) < 1e-6)
        #expect(model.splitOverrides["s1"]?.kind == .pointerDrag)
    }

    @Test func browserTabSplitCommandListedWakesImmediatelyOnCancel() async {
        let store = DaemonStore()
        let p1 = CmuxNextDaemon.PaneID(rawValue: 10)
        let s1 = SurfaceID(rawValue: 100)
        let wsKey = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000099")
        let screen = ScreenSnapshot(id: CmuxNextDaemon.ScreenID(rawValue: 2), active: true, activePane: p1,
                                    layout: .leaf(p1), panes: [PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: s1)])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: wsKey, name: "w", screens: [screen]),
        ]))
        let prov = ProvisionalPane(holding: ProvisionalTab().browser("https://example.com", engine: nil, profile: nil))
        let tx = ClientTransactionID.generate()
        store.intend(.splitPane(pane: p1, direction: .right, ratio: 0.5, provisional: prov), transaction: tx)

        let clock = ContinuousClock()
        let start = clock.now
        let cancelTask = Task { @MainActor in
            await Task.yield()
            _ = store.creations.cancel(pane: prov.handle)
        }
        let listed = await BrowserTabSplitCommand.listed(SurfaceID(rawValue: 9999), in: store, transaction: tx)
        await cancelTask.value
        let elapsed = start.duration(to: clock.now)

        #expect(!listed)
        #expect(elapsed < .seconds(2), "listed() must wake immediately on cancel instead of hanging for 30 s")
    }

    @Test func zoomedCoveredPaneDisappearingEvictsRetiredHostImmediately() throws {
        let model = Self.threePaneModel()
        let provider = TrackingPaneProvider()
        let context = LayoutViewContext(model: model, provider: provider)

        _ = context.host(for: "a")
        _ = context.host(for: "b")
        _ = context.host(for: "c")
        context.retire("b", from: "scr", until: .zoom)
        context.retire("c", from: "scr", until: .zoom)
        #expect(context.retired["b"] != nil)
        #expect(context.retired["c"] != nil)

        // Screen stays zoomed on "a", "c" stays covered, while "b" disappeared from the daemon tree.
        let zoomedWithBCoveredGone = LayoutScreen(
            id: "scr", name: "scr", layout: .splits(.leaf("a")), zoomed: true, coveredPanes: ["c"]
        )
        ZoomedPaneEviction.syncLivePanes([zoomedWithBCoveredGone], in: context)

        #expect(context.retired["b"] == nil, "closed covered pane must be evicted immediately while zoomed")
        #expect(provider.released == ["b"])
        #expect(context.retired["c"] != nil, "still-live covered pane must remain cached until unzoom")

        // Verify LayoutMapping populates coveredPanes iff zoomed.
        let p1 = CmuxNextDaemon.PaneID(rawValue: 1), p2 = CmuxNextDaemon.PaneID(rawValue: 2)
        let wsKey = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000077")
        let layout: LayoutNode = .split(id: CmuxNextDaemon.SplitID(rawValue: 5), resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(p1), b: .leaf(p2))
        let panes = [PaneSnapshot(id: p1, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1))]),
                     PaneSnapshot(id: p2, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 2))])]
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: wsKey, name: "z", screens: [
                ScreenSnapshot(id: CmuxNextDaemon.ScreenID(rawValue: 1), active: true, activePane: p1, zoomedPane: p1, layout: layout, panes: panes),
            ]),
        ]))
        let ws = try #require(store.workspace(id: wsKey.rawValue))
        let mappedZoomed = LayoutMapping.shared.map(ws).screens.first
        #expect(mappedZoomed?.zoomed == true)
        #expect(mappedZoomed?.coveredPanes?.count == 1)

        store.apply(snapshot: DaemonTree(workspaceRevision: 2, workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: wsKey, name: "z", screens: [
                ScreenSnapshot(id: CmuxNextDaemon.ScreenID(rawValue: 1), active: true, activePane: p1, zoomedPane: nil, layout: layout, panes: panes),
            ]),
        ]))
        let mappedUnzoomed = LayoutMapping.shared.map(ws).screens.first
        #expect(mappedUnzoomed?.zoomed == false)
        #expect(mappedUnzoomed?.coveredPanes == nil)
    }

    @Test func atomicCloseSizingRequiresBothClosePolicyAndTerminalReaper() {
        let closeCap = DaemonCapability.closeSizingPolicy.rawValue
        let reaperCap = DaemonCapability.terminalReaperActive.rawValue
        #expect(!LayoutSizingCoordinator.supportsAtomicCloseSizing { _ in false })
        #expect(!LayoutSizingCoordinator.supportsAtomicCloseSizing { $0 == closeCap })
        #expect(!LayoutSizingCoordinator.supportsAtomicCloseSizing { $0 == reaperCap })
        #expect(LayoutSizingCoordinator.supportsAtomicCloseSizing { $0 == closeCap || $0 == reaperCap })
    }
}
