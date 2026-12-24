import AppKit

extension RemoteLayerPaneView {
    /// The status card's state (`remoteLayer.state`).
    public var statusState: String { status.shownState }

    func showError(_ message: String) {
        status.showError(message)
    }

    /// The Preview strip over a build the person has not chosen to use, or none.
    func showPreview(_ shown: Bool, notSealed: Bool = false) {
        status.showPreview(shown, notSealed: notSealed)
    }
}
