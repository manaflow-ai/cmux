public import AppKit

extension GlassPanelView {
    /// A theme glass level whose tint (``Palette/glassTint`` scaled by `level`) refreshes whenever
    /// this panel joins a window or its effective appearance / theme scope changes. Cleared when a
    /// caller explicitly sets ``tintColor``.
    public var themeTintLevel: GlassLevel? {
        get { _themeTintLevel }
        set {
            _themeTintLevel = newValue
            applyColors()
        }
    }

    /// Theme colors: the glass tint, or the fallback's tint and hairline.
    /// Never an accent color.
    func applyColors() {
        if let level = _themeTintLevel {
            _tintColor = performWithTheme { level.tint(Palette.glassTint) }
        }
        if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView {
            glass.tintColor = _tintColor
            return
        }
        performWithTheme {
            tintView?.layer?.backgroundColor = _tintColor?.cgColor
            materialView.layer?.borderColor = Palette.separator.cgColor
        }
    }
}
