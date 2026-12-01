public import AppKit

/// The pane's saved page, retained until its live agent page paints.
@MainActor
public protocol AgentPaneSavedCoverHost: NSView {
    /// The saved page currently shown beneath the live page.
    var launchImageView: NSView? { get }
    /// Defers the cover's deadline while the live page has not painted.
    var launchImageMayClear: (() -> Bool)? { get set }
    /// Notifies the live page when the saved picture leaves.
    var onLaunchImageCleared: (() -> Void)? { get set }
    /// Clears only this cover, preserving any replacement installed meanwhile.
    func clearLaunchImage(ifShowing image: NSView)
    /// Puts this cover back over the live page while the page shows, until the window draws it in place.
    func raiseLaunchImage(ifShowing image: NSView)
}

extension AgentPaneView {
    /// Keeps the saved page until the window shows this view's page in place (``clearPictureWhenShown(limit:_:)``),
    /// raised over the page as it shows (``whenPageShowsOverPicture(_:)``), or `limit` after its paint at the latest.
    public func holdSavedCover(in host: any AgentPaneSavedCoverHost, rebuilt: Bool, limit: Duration) {
        guard let imageView = host.launchImageView else { return }
        standOverPicture()
        holdChromiumPageUntilPainted(rebuilt: rebuilt)
        host.onLaunchImageCleared = { [weak self] in self?.pictureBelowWent() }
        whenPageShowsOverPicture { [weak host, weak imageView] in
            guard let imageView else { return }
            host?.raiseLaunchImage(ifShowing: imageView)
        }
        // A chat's attach can outlast the image deadline, and a page that painted can still show an empty pane
        // until the window draws it in place: the deadline takes the image only once the page showed.
        host.launchImageMayClear = clearPictureWhenShown(limit: limit) { [weak host, weak imageView] in
            guard let imageView else { return }
            host?.clearLaunchImage(ifShowing: imageView)
        }
    }
}
