public import AppKit

extension Glass {
    /// The surface `center`'s toasts draw on now, for a toast-shaped card the center does not draw (the Import
    /// from Chrome card over a page), made as ``CmuxToastView`` makes its own
    /// (``CmuxToastView/makeSurface(look:tuning:cornerRadius:reduceTransparency:hover:)``): its style's look, its
    /// tuning's glass and the shared hover surface (``HoverSurfaceLook``, solid by default) when its toasts draw it,
    /// so a Debug Settings pick or a Solid style reaches both. Leo 2026-11-24: "oh yeah the import from chrome
    /// popup/toast is there too...with yet another kind of \"glass\"". Text on it fits ``toastGround(of:reduceTransparency:)``.
    @MainActor
    public static func makeSurface(toastOf center: CmuxToastCenter, cornerRadius: CGFloat,
                                   reduceTransparency: ReduceTransparency = .shared) -> OverlaySurfaceView {
        let look = center.style.look
        return CmuxToastView.makeSurface(look: look, tuning: center.tuning, cornerRadius: cornerRadius,
                                         reduceTransparency: toastGround(of: center, reduceTransparency: reduceTransparency),
                                         hover: CmuxToastView.hoverLook(for: look))
    }

    /// The ground text on `center`'s toast surface fits, as a toast's own text does: opaque on a Solid style or
    /// the solid hover surface, else `reduceTransparency`'s glass or opaque surface.
    @MainActor
    public static func toastGround(of center: CmuxToastCenter, reduceTransparency: ReduceTransparency = .shared) -> ReduceTransparency {
        let look = center.style.look
        // glass-opaque-allow: the Solid style is a look the person picks in the Toast Playground on purpose, and the hover surface's solid looks are the default Leo named (2026-11-24 "wack bad glass").
        return look.solid || CmuxToastView.hoverLook(for: look) != nil ? .alwaysOpaque : reduceTransparency
    }
}
