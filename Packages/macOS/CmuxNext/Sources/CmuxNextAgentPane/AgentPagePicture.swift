public import AppKit

/// A page's kept picture and where its pixels go in the pane that draws it.
///
/// A page under a native row (a New Tab page under its address row) is pictured without the row: the picture is the
/// web contents, smaller than the pane's content area. Kept by the area's size alone it was never found again, or it
/// drew top-left over the row. The picture carries its own rectangle, so the pane draws it under the row it has now.
public struct AgentPagePicture {
    /// The picture, at the page's point size.
    public var image: NSImage
    /// Where the picture's pixels go in the pane's content area: points, origin top-left, y down. It is the web
    /// contents' rectangle (``AgentPaneView/pictureArea``), not the page view's frame, which is a point taller in
    /// Chromium; its size is the image's.
    public var page: CGRect
    /// The content area's size when the picture was taken. A picture is drawn only in an area of this size.
    public var pane: CGSize

    public init(image: NSImage, page: CGRect, pane: CGSize) {
        self.image = image
        self.page = page
        self.pane = pane
    }

    /// A picture of the whole content area: a page with no native row above it.
    public init(filling image: NSImage) {
        self.init(image: image, page: CGRect(origin: .zero, size: image.size), pane: image.size)
    }

    /// Draws `image` in `cover`, a view across a pane's content area, at the backing `scale`. Without a `place`, or
    /// with one at the area's origin, the cover's own layer draws it top-left at its point size. With a `place`
    /// (``page``) further in, a view inside the cover draws it there and stays at the area's top-left when the area
    /// resizes: the picture lies under the row the pane has now, and the cover is still the whole area for everything
    /// that reads it.
    @MainActor
    public static func draw(_ image: NSImage, at place: CGRect?, in cover: NSView, scale: CGFloat) {
        var drawn = cover
        if let place, place.origin != .zero {
            let y = cover.isFlipped ? place.minY : cover.bounds.height - place.maxY
            drawn = NSView(frame: CGRect(x: place.minX, y: y, width: place.width, height: place.height))
            drawn.wantsLayer = true
            drawn.autoresizingMask = cover.isFlipped ? [.maxXMargin, .maxYMargin] : [.maxXMargin, .minYMargin]
            cover.addSubview(drawn)
        }
        drawn.layer?.contentsGravity = .topLeft
        drawn.layer?.contentsScale = image.recommendedLayerContentsScale(scale)
        drawn.layer?.contents = image.layerContents(forContentsScale: drawn.layer?.contentsScale ?? scale)
    }
}

extension AgentPaneView {
    /// Where this page's web contents lie in the view, as ``AgentPagePicture/page`` gives it: points, origin top-left,
    /// y down. The view fills its pane's content area, so it is the rectangle in the area too.
    public var pictureArea: CGRect {
        let area = topBar.contentFrame(in: bounds)
        return CGRect(x: area.minX - bounds.minX, y: isFlipped ? area.minY - bounds.minY : bounds.maxY - area.maxY,
                      width: area.width, height: area.height)
    }
}
