import AppKit
import CmuxNextCompat
import CmuxNextDesign

// The model and design-token observation (split from TabStripView.swift, cx-5jqsb).
extension TabStripView {
    func startObserving() {
        guard observationTask == nil else { return }
        let model = model
        observationTask = Task { [weak self] in
            let changes = ObservationStream { ModelSnapshot(model) }
            for await _ in changes {
                guard let self else { return }
                self.syncFromModel()
            }
        }
    }

    /// Pauses or resumes design-token observation while this strip's workspace is parked off screen.
    public func setTokenObservationPaused(_ paused: Bool) {
        tokenGate.setPaused(paused, onResumeChanged: { applyTokenSnapshot(Self.currentTokenSnapshot(), animated: false) }, start: { window != nil ? [makeTokenObservation()] : [] })
    }

    func startObservingTokens() {
        tokenGate.start {
            let (current, later) = ObservationStream.current({ Self.currentTokenSnapshot() })
            applyTokenSnapshot(current, animated: false)
            return [Task { [weak self] in for await snapshot in later { self?.applyTokenSnapshot(snapshot, animated: true) } }.owned()]
        }
    }

    private static func currentTokenSnapshot() -> TokenSnapshot {
        TokenSnapshot(metrics: TabStripMetrics(), titleFont: Typography.tabTitle.pointSize, trailingButtons: TabTunables.effectiveTrailingButtons,
                      groupLook: GroupChipGlass.current, cellLooks: CellLooks())
    }

    private func makeTokenObservation() -> OwnedTask {
        let (_, later) = ObservationStream.current({ Self.currentTokenSnapshot() })
        return Task { [weak self] in for await snapshot in later { self?.applyTokenSnapshot(snapshot, animated: true) } }.owned()
    }

    private func applyTokenSnapshot(_ snapshot: TokenSnapshot, animated: Bool) {
        // The chips repaint in place: the look never changes their size.
        for chip in groups.chips.values { chip.look = snapshot.groupLook }
        if snapshot.cellLooks != cellLooks {
            let layoutChanged = snapshot.cellLooks.tabLayout != cellLooks.tabLayout || snapshot.cellLooks.chromeStyle != cellLooks.chromeStyle || snapshot.cellLooks.cornerFlush != cellLooks.cornerFlush || snapshot.cellLooks.sidebarBorderWidth != cellLooks.sidebarBorderWidth || snapshot.cellLooks.sidebarSide != cellLooks.sidebarSide
            cellLooks = snapshot.cellLooks
            if layoutChanged { reportedCornerFlush = false; needsLayout = true }
            for cell in cells.values { cell.layoutLayers(); cell.updateColors(animated: false) }
        }
        if snapshot.metrics != metrics || snapshot.titleFont != tabTitleFontSize || snapshot.trailingButtons != trailingButtons {
            applyTokens(animated: animated)
        }
    }

    /// Current tab title font size, for change detection.
    var tabTitleFontSize: CGFloat { cells.values.first?.titleFont.pointSize ?? Typography.tabTitle.pointSize }
}
