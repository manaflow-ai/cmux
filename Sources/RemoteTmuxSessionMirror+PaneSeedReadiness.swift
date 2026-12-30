import CmuxTerminal
import Foundation

/// The signals a held pane seed waits on: a surface becoming ready, and the frames a pane's
/// surface renders while its seed waits for tmux's grid. Each is held only while some seed
/// still waits, and ``handlePaneSeedReadiness(paneId:)`` answers both.
@MainActor
extension RemoteTmuxSessionMirror {
    func retainPaneSeedReadinessSignalsIfNeeded() {
        guard paneSeedReadinessObserverTokens.isEmpty else { return }
        let center = NotificationCenter.default
        paneSeedReadinessObserverTokens = [
            center.addObserver(
                forName: .terminalSurfaceDidBecomeReady,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self,
                          let surface = notification.object as? TerminalSurface,
                          let paneId = self.tmuxPaneIdByControlSurface[surface.id] else { return }
                    self.handlePaneSeedReadiness(paneId: paneId)
                }
            },
        ]
    }

    func retainPaneSeedFrameDemandIfNeeded(paneId: Int) {
        guard paneSeedFrameDemandReleases[paneId] == nil,
              pendingPaneSeedBytes[paneId] != nil
                || deferredFullPaneReseeds.contains(paneId),
              let view = paneSeedSurfaceView(paneId: paneId) else { return }
        paneSeedFrameDemandReleases[paneId] = view.retainLocalRenderedFrameNotifications()
        paneSeedFrameObserverTokens[paneId] = NotificationCenter.default.addObserver(
            forName: .ghosttyDidRenderFrame,
            object: view,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePaneSeedReadiness(paneId: paneId)
            }
        }
    }

    private func paneSeedSurfaceView(paneId: Int) -> GhosttyNSView? {
        guard let windowId = windowIdByPane[paneId],
              let panel = windowMirrorByWindowId[windowId]?.panel(forPane: paneId) else {
            return nil
        }
        return panel.hostedView.surfaceView
    }

    func releasePaneSeedFrameDemandIfIdle(paneId: Int) {
        guard pendingPaneSeedBytes[paneId] == nil,
              !deferredFullPaneReseeds.contains(paneId) else { return }
        releasePaneSeedFrameDemand(paneId: paneId)
    }

    func releasePaneSeedFrameDemand(paneId: Int) {
        paneSeedFrameDemandReleases.removeValue(forKey: paneId)?()
        if let token = paneSeedFrameObserverTokens.removeValue(forKey: paneId) {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func releasePaneSeedReadinessSignalsIfIdle() {
        guard pendingPaneSeedBytes.isEmpty,
              deferredFullPaneReseeds.isEmpty else { return }
        releasePaneSeedReadinessSignals()
    }

    func releasePaneSeedReadinessSignals() {
        let center = NotificationCenter.default
        for token in paneSeedReadinessObserverTokens { center.removeObserver(token) }
        paneSeedReadinessObserverTokens.removeAll(keepingCapacity: false)
    }
}
