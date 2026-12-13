public import CmuxNextDesign

/// `layout.splitSizing` (plans/cmux-next/column-sizing.md). A split keeps
/// its pane's half by default in cmux-tui; `even` follows it with ratio
/// intents that give every pane along the split axis of that chain an equal
/// share. Interim: one store op with a sizing policy replaces this once the
/// layout reducer crate has it.
extension LayoutModel {
    /// The override, else the live setting while `followsDesignMetrics` is
    /// on, else even.
    public var splitSizing: SplitSizing {
        splitSizingOverride ?? (followsDesignMetrics ? DesignSettings.shared.splitSizing : .even)
    }

    /// The ratio changes splitting `pane` along `axis` needs (empty for
    /// `halve`, or when the pane is not shown here). Compute before the
    /// split: they name existing splits only. `removing` is a pane the same
    /// move closes (a dragged tab's emptied pane): the changes are computed
    /// without it, as the drop preview shows (`DropPreviewLayout`, #22287).
    public func splitSizingChanges(splitting pane: PaneID, axis: SplitAxis, removing: PaneID? = nil) -> [SplitRatioChange] {
        guard splitSizing == .even, let layout = screen(containing: pane)?.layout else { return [] }
        struct Request: Encodable { var layout: ScreenLayout, pane: PaneID, axis: SplitAxis, removing: PaneID?, even = true }
        let reply: EvenSplitRatios.Reply? = LayoutRules.call("layout_model_split_sizing",
                                                             Request(layout: layout, pane: pane, axis: axis, removing: removing))
        return reply?.changes ?? []
    }

    /// The ratio intents a tab drop that splits `pane` at `zone` sends once its move landed: the
    /// ones its drop target previews (`DropPreviewLayout.ratioChanges`), so the panes land where the
    /// target drew them. Compute before the move. A drop the preview cannot predict (a column with
    /// rows) sends the split's own sizing.
    public func dropSizingChanges(splitting pane: PaneID, zone: PaneDropZone, removing: PaneID?) -> [SplitRatioChange] {
        guard let screen = screen(containing: pane), let axis = zone.splitAxis else { return [] }
        let preview = DropPreviewLayout(splitting: pane, zone: zone, in: screen.layout, removing: removing,
                                        evenSizing: splitSizing == .even, equalizesClose: !screen.zoomed)
        return preview?.ratioChanges ?? splitSizingChanges(splitting: pane, axis: axis, removing: removing)
    }

    /// Sends `changes` as one batched ended-sizes intent per screen (after the split succeeded).
    public func applySplitSizing(_ changes: [SplitRatioChange]) {
        guard !changes.isEmpty else { return }
        splitSizingDepth += 1; defer { splitSizingDepth -= 1 }
        LayoutSizingBatch.send(ratios: changes, widths: [], transaction: nil, in: self)
    }

    /// Shows the sizing of a split the caller is about to show (Cmd-D, Cmd-Shift-D), in this
    /// turn and with nothing sent: the split and its chain's new sizes reach the window in one
    /// layout, so the frame that shows the split shows every pane of the chain at its new size,
    /// never the split first and its sizing after the daemon's reply. The sizes stay over the daemon's
    /// snapshots until ``commitSplitSizing(_:)`` or ``cancelSplitSizing(_:)``.
    ///
    /// - Parameter changes: ``splitSizingChanges(splitting:axis:)``, computed before the split.
    /// - Returns: The pending sizing, for ``commitSplitSizing(_:)`` or ``cancelSplitSizing(_:)``.
    public func showSplitSizing(_ changes: [SplitRatioChange]) -> PendingSplitSizing {
        let sizing = PendingSplitSizing(changes: changes, transaction: .make())
        for change in changes {
            holdSplitRatio(change.split, ratio: change.ratio, transaction: sizing.transaction)
        }
        return sizing
    }

    /// ``showSplitSizing(_:)`` of splitting `pane` along `axis` (``splitSizingChanges(splitting:axis:removing:)``), nil when
    /// nothing moves: what a split the caller is about to show holds until ``settleSplitSizing(_:landed:)``.
    public func showSplitSizing(splitting pane: PaneID, axis: SplitAxis) -> PendingSplitSizing? {
        let changes = splitSizingChanges(splitting: pane, axis: axis)
        return changes.isEmpty ? nil : showSplitSizing(changes)
    }

    /// Ends `sizing`: ``commitSplitSizing(_:)`` once its split `landed`, else ``cancelSplitSizing(_:)``.
    public func settleSplitSizing(_ sizing: PendingSplitSizing?, landed: Bool) {
        guard let sizing else { return }
        if landed { commitSplitSizing(sizing) } else { cancelSplitSizing(sizing) }
    }

    /// The split landed: sends the sizing's ratio intents to the daemon as one atomic batch, under the transaction
    /// that shows them, so its echo confirms what the window already shows (nothing moves). A
    /// split another gesture took over since (a divider drag) keeps that gesture's value.
    public func commitSplitSizing(_ sizing: PendingSplitSizing) {
        let active = sizing.changes.filter { showsSplitRatio($0.split, of: sizing.transaction) }
        guard !active.isEmpty else { return }
        splitSizingDepth += 1; defer { splitSizingDepth -= 1 }
        LayoutSizingBatch.send(ratios: active, widths: [], transaction: sizing.transaction, in: self)
    }

    /// The split was refused: the sizing goes away with it, and the chain shows the daemon's
    /// sizes again (the store undoes the split in the same turn).
    public func cancelSplitSizing(_ sizing: PendingSplitSizing) {
        rejectTransaction(sizing.transaction)
    }

    /// Shows `ratio` for `split` under `transaction` and sends nothing: a split's even sizing in
    /// the key's frame, before the daemon made the split (``showSplitSizing(_:)``). It stays over
    /// every daemon snapshot until ``setSplitRatio(_:ratio:transaction:phase:)`` ends it under the
    /// same transaction or ``rejectTransaction(_:)`` drops it.
    func holdSplitRatio(_ split: SplitID, ratio: Double, transaction: LayoutTransactionID) {
        let ratio = min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
        updateScreen(where: { $0.ratio(of: split) != nil }) { $0.settingRatio(ratio, for: split) }
        splitOverrides[split] = GestureOverride(value: ratio, transaction: transaction, ended: false, kind: .pendingSplitSizing)
    }

    /// Whether `split` still shows the value `transaction` set (no later gesture took it over).
    func showsSplitRatio(_ split: SplitID, of transaction: LayoutTransactionID) -> Bool {
        splitOverrides[split]?.transaction == transaction
    }
}
