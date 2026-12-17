import AppKit

extension MessagesLabHomeView {
    /// Sets how the chat ends at its top under the avatar and the name pill, live.
    ///
    /// Call after ``applyTheme(active:measuredAccent:)`` (the bands take the theme's background) and
    /// again whenever the style or the theme changes; the same style again only re-reads the colours.
    /// Replaces ``setHeaderGlass()``'s band (``HomeTopFadeStyle/glassBand`` is that band). A pane with
    /// no header (``setBareTop()``) ignores it.
    ///
    /// - Parameter style: the look; Home reads it from Debug Settings > Home > Top of the chat.
    public func setTopFadeStyle(_ style: HomeTopFadeStyle) {
        controller.host.paneHeader.useGlassPill()
        controller.host.applyTopFadeStyle(style)
    }

    /// The current top fade style (nil before ``setTopFadeStyle(_:)``).
    public var topFadeStyle: HomeTopFadeStyle? { controller.host.topFadeStyle }

    /// cmux (Aziz 2026-12-16): the Chief page's name pill and message box without glass, live
    /// (``HomeSurfaceLook``; Debug Settings > Home > Chief surfaces). Glass leaves both as they are.
    /// The top of the chat is the host's to set (``HomeSurfaceLook/topFade``).
    public func setSurfaceLook(_ look: HomeSurfaceLook) {
        controller.host.surfaceLook = look
        controller.host.applySurfaceLook()
    }

    /// The current surface look.
    public var surfaceLook: HomeSurfaceLook { controller.host.surfaceLook }
}

extension HostView {
    /// Paints the name pill and the message box in ``surfaceLook`` from this pane's own theme.
    func applySurfaceLook() {
        let look = surfaceLook
        let apply = {
            let background = Fixture.background, light = Fixture.lightAppearance
            self.paneHeader.applySurfaceLook(look, background: background, light: light)
            self.fieldChrome.applySurfaceLook(look, background: background, light: light)
        }
        if let demo { demo.scope(apply) } else { apply() }
    }
}
