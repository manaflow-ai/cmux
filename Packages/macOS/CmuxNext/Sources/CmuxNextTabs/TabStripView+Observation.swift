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
        tokenGate.setPaused(paused, onResumeChanged: {
            applyTokenSnapshot(TokenSnapshot(metrics: TabStripMetrics(), titleFont: Typography.tabTitle.pointSize,
                                             trailingButtons: TabTunables.effectiveTrailingButtons,
                                             groupLook: GroupChipGlass.current, cellLooks: CellLooks()), animated: false)
        }, start: { [makeTokenObservation()] })
    }

    func startObservingTokens() { tokenGate.start { [makeTokenObservation()] } }

    private func makeTokenObservation() -> OwnedTask {
        Task { [weak self] in
            let changes = ObservationStream {
                TokenSnapshot(metrics: TabStripMetrics(), titleFont: Typography.tabTitle.pointSize, trailingButtons: TabTunables.effectiveTrailingButtons,
                              groupLook: GroupChipGlass.current, cellLooks: CellLooks())
            }
            for await snapshot in changes { self?.applyTokenSnapshot(snapshot, animated: true) }
        }.owned()
    }

    private func applyTokenSnapshot(_ snapshot: TokenSnapshot, animated: Bool) {
        // The chips repaint in place: the look never changes their size.
        for chip in groups.chips.values { chip.look = snapshot.groupLook }
        if snapshot.cellLooks != cellLooks {
            // The cells resolve these looks as they draw; their metrics are unchanged, so redraw them here.
            cellLooks = snapshot.cellLooks
            for cell in cells.values {
                cell.layoutLayers()
                cell.updateColors(animated: false)
            }
        }
        if snapshot.metrics != metrics || snapshot.titleFont != tabTitleFontSize || snapshot.trailingButtons != trailingButtons {
            applyTokens(animated: animated)
        }
    }

    /// Current tab title font size, for change detection.
    var tabTitleFontSize: CGFloat { cells.values.first?.titleFont.pointSize ?? Typography.tabTitle.pointSize }
}
