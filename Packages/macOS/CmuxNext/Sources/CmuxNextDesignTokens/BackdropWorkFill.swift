public import CoreGraphics

/// How a side-framed work (the painting at full height on the right of its image, over a blurred,
/// darkened copy of itself) fills the window with the painting alone when no
/// `appearance.backgroundPlacement` places it: the work, as a picture of its own, in
/// ``BackdropPlacement/centeredFill``. The part comes from the catalog (`art/manifest.json` `work`).
///
/// The math is Rust's (`cmux-config` `backdrop_work_fill`, the spec and its tests); this is its
/// mirror for drawing, built on the ``BackdropPlacement`` mirror, because the art layer lays out on
/// every resize and a call through the app FFI per frame buys nothing. `BackdropWorkFillTests`
/// checks it against the table the Rust tests write
/// (`cmux-tui/crates/cmux-config/tests/fixtures/backdrop-work-fill-cases.json`).
///
/// Unit rects are fractions of the picture, top-left origin, like ``BackdropPlacement``.
/// ``layerContentsRect(work:)`` is the art layer's `contentsRect` showing `work` in a bottom-left
/// layer (Rust `layer_contents_rect`); ``shown(work:image:view:)`` the part of the picture a view
/// shows, `work` when either has no area (Rust `shown`); ``drawnFrame(work:image:in:)`` where the
/// whole picture is drawn in a bottom-left `bounds`, the glass lens's image rect (Rust `drawn_rect`).
public nonisolated struct BackdropWorkFill {
    public nonisolated init() {}
    public static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    public static func layerContentsRect(work: CGRect) -> CGRect {
        CGRect(x: work.minX, y: 1 - work.maxY, width: work.width, height: work.height)
    }
    public static func shown(work: CGRect, image: CGSize, view: CGSize) -> CGRect {
        guard let seen = BackdropPlacement.centeredFill.visible(image: part(work, image), view: view)?.contents else { return work }
        return CGRect(x: work.minX + seen.minX * work.width, y: work.minY + seen.minY * work.height,
                      width: seen.width * work.width, height: seen.height * work.height)
    }
    public static func drawnFrame(work: CGRect, image: CGSize, in bounds: CGRect) -> CGRect? {
        guard let drawn = BackdropPlacement.centeredFill.drawnFrame(image: part(work, image), in: bounds) else { return nil }
        let size = CGSize(width: drawn.width / work.width, height: drawn.height / work.height)
        return CGRect(x: drawn.minX - work.minX * size.width, y: drawn.maxY + work.minY * size.height - size.height,
                      width: size.width, height: size.height)
    }
    static func part(_ work: CGRect, _ image: CGSize) -> CGSize { CGSize(width: work.width * image.width, height: work.height * image.height) }
}
