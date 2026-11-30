public import CoreGraphics

/// A part of a picture aspect-filled over a view: how a side-framed work (the painting at full
/// height on the right of its image, over a blurred, darkened copy of itself) fills the window
/// with the painting alone when no `appearance.backgroundPlacement` places it. The part comes from
/// the catalog (`art/manifest.json` `work`, computed by cmux-design-core `art::side_work_rect`); this
/// is the layout on each resize, beside ``BackdropPlacement``'s.
///
/// Rects use a top-left origin, y growing down, unit rects as fractions of the picture, like
/// ``BackdropPlacement``; the layer and window rects flip them for a bottom-left layer.
public nonisolated struct BackdropWorkFill {
    public nonisolated init() {}
    /// The whole picture: a work that fills its image.
    public static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// The art layer's `contentsRect` showing `work` (top-left) in a bottom-left layer: its
    /// gravity, aspect fill, then covers the layer with that part.
    public static func layerContentsRect(work: CGRect) -> CGRect {
        CGRect(x: work.minX, y: 1 - work.maxY, width: work.width, height: work.height)
    }

    /// The part of the picture a `view`-sized view shows when `work` is aspect-filled over it,
    /// centered (unit, top-left); the whole picture's part when either has no area.
    public static func shown(work: CGRect, image: CGSize, view: CGSize) -> CGRect {
        let part = CGSize(width: work.width * image.width, height: work.height * image.height)
        guard part.width > 0, part.height > 0, view.width > 0, view.height > 0 else { return work }
        let scale = max(view.width / part.width, view.height / part.height)
        let seen = CGSize(width: view.width / scale / image.width, height: view.height / scale / image.height)
        return CGRect(x: work.midX - seen.width / 2, y: work.midY - seen.height / 2, width: seen.width, height: seen.height)
    }

    /// Where the whole picture is drawn in a bottom-left `bounds` when `work` is aspect-filled over
    /// it (the glass lens's image rect): it runs past the view on the sides the work leaves out.
    /// Nil when either has no area.
    public static func drawnFrame(work: CGRect, image: CGSize, in bounds: CGRect) -> CGRect? {
        let part = CGSize(width: work.width * image.width, height: work.height * image.height)
        guard part.width > 0, part.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = max(bounds.width / part.width, bounds.height / part.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        // The work's center sits on the view's center.
        let minX = bounds.midX - work.midX * size.width
        let maxY = bounds.midY + work.midY * size.height
        return CGRect(x: minX, y: maxY - size.height, width: size.width, height: size.height)
    }
}
