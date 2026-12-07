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

    public func setTokenObservationPaused(_ paused: Bool) {
        tokenGate.setPaused(paused, onResumeChanged: { applyTokenSnapshot(Self.currentTokenSnapshot(), animated: false) }, start: { window != nil ? [makeTokenObservation()] : [] })
    }

    func startObservingTokens() { tokenGate.start { [makeTokenObservation()] } }

    private static func currentTokenSnapshot() -> TokenSnapshot {
        TokenSnapshot(metrics: TabStripMetrics(), titleFont: Typography.tabTitle.pointSize, trailingButtons: TabTunables.effectiveTrailingButtons, groupLook: GroupChipGlass.current, cellLooks: CellLooks())
    }

    private func makeTokenObservation() -> OwnedTask {
        Task { [weak self] in
            for await snapshot in ObservationStream({ Self.currentTokenSnapshot() }) { self?.applyTokenSnapshot(snapshot, animated: true) }
        }.owned()
    }

    private func applyTokenSnapshot(_ snapshot: TokenSnapshot, animated: Bool) {
        for chip in groups.chips.values { chip.look = snapshot.groupLook }
        if snapshot.cellLooks != cellLooks {
            cellLooks = snapshot.cellLooks
            for cell in cells.values { cell.layoutLayers(); cell.updateColors(animated: false) }
        }
        if snapshot.metrics != metrics || snapshot.titleFont != tabTitleFontSize || snapshot.trailingButtons != trailingButtons {
            applyTokens(animated: animated)
        }
    }

    /// Current tab title font size, for change detection.
    var tabTitleFontSize: CGFloat { cells.values.first?.titleFont.pointSize ?? Typography.tabTitle.pointSize }
}
