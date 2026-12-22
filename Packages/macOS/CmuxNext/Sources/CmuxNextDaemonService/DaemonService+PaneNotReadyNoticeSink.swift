public import CmuxNextCompat

extension DaemonService: PaneNotReadyNoticeSink {
    public func showPaneNotReady(command: String, reference: String) {
        showPaneNotReady(PaneNotReady(command: command, reference: reference))
    }
}
