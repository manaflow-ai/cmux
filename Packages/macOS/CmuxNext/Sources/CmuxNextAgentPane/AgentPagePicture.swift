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
    /// The theme the page drew in (``AgentPaneView/themeKey(in:surface:)``); nil for a picture of no known theme, which
    /// stands for any. A picture of another theme than its pane's is never drawn: it showed the page in the colors
    /// of where it was taken, then the page changed under the person (Leo, 2026-12-09: "the same unthemed flicker").
    public var theme: String?

    /// Whether a picture of `kept` may cover a pane of `asked`: either side unknown, or the same theme.
    public static func sameTheme(_ kept: String?, _ asked: String?) -> Bool {
        guard let kept, let asked else { return true }
        return kept == asked
    }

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
        // Counted pixels only: a picture drawn on demand (a drawing handler, a PDF) has none and keeps the recommended scale.
        let pixelsWide = image.representations.filter { !($0 is NSCustomImageRep) && !($0 is NSPDFImageRep) }.map(\.pixelsWide).max() ?? 0
        drawn.layer?.contentsScale = wholeScale(pixelsWide: pixelsWide, pointsWide: image.size.width) ?? image.recommendedLayerContentsScale(scale)
        drawn.layer?.contents = image.layerContents(forContentsScale: drawn.layer?.contentsScale ?? scale)
    }

    /// The whole number of pixels a point a picture holds, when its pixels at that number are within a point of its
    /// declared width; nil for a picture at another scale, or with no pixels to count.
    ///
    /// A layer's recommended scale comes from a picture's pixels against its declared points, both axes together. A
    /// picture declared part of a point off its pixels (a page in a pane of half-point size, which Chromium sizes in
    /// whole points; before 2026-12-08, every picture of a page that fills its view) got a scale a fraction off a whole
    /// one and was drawn that fraction smaller or larger than the page it stood in for: the page moved when the live
    /// one arrived, most on its right side. At its whole scale a picture's pixels lie one to one from its top-left
    /// corner, as the live page's do.
    ///
    /// - Parameters:
    ///   - pixelsWide: The picture's width in pixels.
    ///   - pointsWide: The width the picture is declared at, in points.
    static func wholeScale(pixelsWide: Int, pointsWide: CGFloat) -> CGFloat? {
        guard pixelsWide > 0, pointsWide > 0 else { return nil }
        let whole = (CGFloat(pixelsWide) / pointsWide).rounded()
        guard whole >= 1, abs(CGFloat(pixelsWide) / whole - pointsWide) < 1 else { return nil }
        return whole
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
