import CmuxNextDesign
import Foundation

/// Standalone coordinator for batched legacy sizing writes, pending split-sizing cancellation,
/// close-handoff superseding, and atomic close-sizing sync suppression on ``LayoutModel``.
public struct LayoutSizingBatch {
    public init() {}
    public static var defaultSplitSizingEven: Bool { DesignSettings.shared.splitSizing == .even }
    public static var defaultFitColumns: Bool { DesignSettings.shared.newColumnWidth == .fitScreen }
    /// True while synchronously emitting either close- or split-equalization intents.
    public static func isEmitting(in model: LayoutModel) -> Bool {
        model.closeSizingDepth > 0 || model.splitSizingDepth > 0
    }

    /// Drops any un-committed pending split-sizing overrides (e.g. when a pending split creation is cancelled).
    public static func cancelPendingSplitSizing(in model: LayoutModel) {
        let transactions = Set(model.splitOverrides.values.filter { $0.kind == .pendingSplitSizing && !$0.ended }.map(\.transaction))
        guard !transactions.isEmpty else { return }
        for transaction in transactions { model.replies.forget(transaction) }
        model.splitOverrides = model.splitOverrides.filter { !($0.value.kind == .pendingSplitSizing && !$0.value.ended) }
        model.showOverlaid()
    }

    /// Sends `ratios` and `widths` grouped per screen through `EndedValues` (one atomic `set-layout-sizes` batch per screen).
    static func send(ratios: [SplitRatioChange], widths: [ColumnResize], transaction: LayoutTransactionID?, in model: LayoutModel) {
        var perScreen: [(screen: ScreenID, values: [DividerDragValue])] = []
        func append(_ value: DividerDragValue, on screenID: ScreenID) {
            if let index = perScreen.firstIndex(where: { $0.screen == screenID }) {
                perScreen[index].values.append(value)
            } else {
                perScreen.append((screenID, [value]))
            }
        }
        for change in ratios {
            guard let screen = model.screens.first(where: { $0.layout.ratio(of: change.split) != nil }) else { continue }
            append(.ratio(change.split, change.ratio), on: screen.id)
        }
        for resize in widths {
            guard let screen = model.screens.first(where: { $0.layout.columns.contains { $0.id == resize.column } }) else { continue }
            append(.width(resize.column, resize.width), on: screen.id)
        }
        for (index, group) in perScreen.enumerated() {
            let tx = (index == 0 ? transaction : nil) ?? .make()
            _ = EndedValues(group.values, transaction: tx).send(in: model)
        }
    }

    /// Pending split-sizing overrides in `pane`'s own split tree (never touches live pointer drags or other columns/rows).
    static func pendingSplitSizingSplits(containing pane: PaneID, in model: LayoutModel) -> Set<SplitID> {
        guard let layout = model.daemonScreens.first(where: { $0.layout.contains(pane) })?.layout else { return [] }
        let tree: SplitNode? = switch layout {
        case let .splits(root): root
        case let .columns(columns): columns.first { $0.root.contains(pane) }?.tree(containing: pane)
        }
        guard let tree else { return [] }
        return Set(model.splitOverrides.compactMap { split, override in
            override.kind == .pendingSplitSizing && tree.ratio(of: split) != nil ? split : nil
        })
    }

    static func handOffClose(_ pane: PaneID, existing: PaneCloseHold, in model: LayoutModel) -> PendingPaneClose {
        let close = PendingPaneClose(pane: pane, successor: nil, transaction: .make())
        model.paneCloses[pane]?.transaction = close.transaction
        model.paneCloses[pane]?.settled = false
        model.paneCloses[pane]?.handedOff = false
        model.closeFocus.rekeyClosed(from: existing.transaction, to: close)
        model.supersedeSentRatios(existing.splits.union(pendingSplitSizingSplits(containing: pane, in: model)))
        model.supersedeSentWidths(existing.columns)
        model.showOverlaid()
        return close
    }

    /// Before a daemon tree shows. With atomic close sizing the daemon sizes a close in the close's own commit, so its
    /// tree is what shows and no size is kept or sent. That tree reaches the app as two events, though (the pane's
    /// removal, then the layout): a tree between them has the pane out and the old sizes (`lagging`), and a shown
    /// close keeps its sizes over it until the screen's layout arrives, whatever sizes that layout has.
    static func prepareSync(previous: [LayoutScreen], newScreens: [LayoutScreen], landed: Set<PaneID>, lagging: Set<ScreenID> = [],
                            in model: LayoutModel) {
        if model.atomicCloseSizing {
            let late = lagging.isEmpty ? [] : newScreens.filter { lagging.contains($0.id) }
            model.landedCloseSizes.keep(in: late)
            guard !late.isEmpty else { return }
            model.landedCloseSizes.pruneStale(from: previous, to: late)
            model.noteLandedCloses(from: previous, to: late, landed: landed)
        } else {
            model.landedCloseSizes.pruneStale(from: previous, to: newScreens)
            model.noteLandedCloses(from: previous, to: newScreens, landed: landed)
        }
    }

    /// The shown closes that left the daemon's tree in `newScreens`, and those of them whose command
    /// carried `close_sizing` (`PaneCloseHold.sizedByDaemon`), read before the snapshot resolves the holds.
    static func landedCloses(_ closes: [PaneID: PaneCloseHold], in newScreens: [LayoutScreen]) -> (all: Set<PaneID>, sizedByDaemon: Set<PaneID>) {
        let landed = Set(closes.keys.filter { pane in !newScreens.contains { $0.contains(pane) } })
        return (landed, landed.filter { closes[$0]?.sizedByDaemon != false })
    }

    static func finishSync(previous: [LayoutScreen], newScreens: [LayoutScreen], landed: Set<PaneID>,
                           sizedByDaemon: Set<PaneID>, in model: LayoutModel) {
        // Keep fenced fallback close-sizing active for un-shown external closes (shell exit / Ctrl+D / CLI);
        // shown UI closes are in `landed` (ignored) and daemon-equalized closes emit 0 ratio/width changes.
        // An atomic-close daemon sizes only closes whose command carries `close_sizing`: a pane a tab move
        // emptied lands unsized (33/66 after a 3-pane merge, #77094), so it is sized here like an un-shown close.
        // Without atomic close sizing every shown close is in `landed`: `noteLandedCloses` sized it.
        let skipped = model.atomicCloseSizing ? sizedByDaemon : landed
        model.applyCloseSizing(from: previous, to: newScreens, landed: skipped)
        if !model.atomicCloseSizing { model.flushLandedCloseSizes() }
    }
}
