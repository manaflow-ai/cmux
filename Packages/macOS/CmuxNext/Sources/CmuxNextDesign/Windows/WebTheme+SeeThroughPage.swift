nonisolated extension WebTheme {
    /// Marks the document as a see-through Chromium page, for ``bootstrapScript``'s page background
    /// rule. Its page host runs it before the bootstrap.
    ///
    /// Chromium gives the page view the root background color the document reports before its first
    /// paint (`WebContentsImpl::OnBackgroundColorChanged`) and never a later one, and on macOS that
    /// color is what the page's compositor draws under the document, over the see-through default. A
    /// chat or New Tab page first painted in an opaque window kept the opaque theme color there: a
    /// window picture set later stayed hidden behind it, and a theme change left the old color where
    /// the document is clear.
    ///
    /// With the mark the bootstrap paints the page color as an image layer (`linear-gradient(c, c)`)
    /// and the root's background color stays clear: the same pixels, and no opaque root color for the
    /// document to report.
    public static let seeThroughPageScript = "window.cmuxSeeThroughPage = true;"

    /// Applies this theme, installing ``bootstrapScript`` first when document-start missed it (or a
    /// page fallback stubbed `window.cmuxTheme` before it ran). Pass `seeThrough: true` on Chromium
    /// pages so a healed root paints a `linear-gradient(...)` layer instead of an opaque root color.
    public func ensureAndApplyScript(seeThrough: Bool = false) -> String {
        let prefix = seeThrough ? "\(Self.seeThroughPageScript)\n" : ""
        return "if (!(window.cmuxTheme && window.cmuxTheme.bootstrapped)) {\n\(prefix)\(Self.bootstrapScript)\n}\n\(applyScript)"
    }
}
