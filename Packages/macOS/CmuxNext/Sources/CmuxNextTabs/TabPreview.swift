public import CoreGraphics

/// Supplies hover-card thumbnails. The App implements it with a snapshot of
/// the terminal or web view; the demo draws fake content.
public protocol TabPreviewProvider: AnyObject {
    /// A thumbnail for `tab`, at most `maxPixelSize`. Nil: the card has no picture of the tab.
    func previewImage(for tab: TabID, maxPixelSize: CGSize) async -> CGImage?
    /// Whether a picture of `tab` is known now (one kept from before, or one its content can give), read
    /// when its card opens: the card has a picture frame only for a tab with one, and a tab with none gets the
    /// compact card (title, place, memory), never an empty frame (Leo 2026-11-22: "if the previews dont show
    /// up, what's the point?").
    func hasPreview(for tab: TabID) -> Bool
}

extension TabPreviewProvider {
    /// A provider that cannot tell: the card shows the frame and folds it if no picture comes.
    public func hasPreview(for tab: TabID) -> Bool { true }
}
