public import CmuxNextDesignTokens

extension ThemeTokens {
    /// `mark`'s hue in this theme: the system color of the theme's mode (for `attention`, the
    /// theme's own yellow, ``attention``, so the sidebar and the tab strip draw one dot), its lightness moved
    /// (toward white on a dark row, black on a light one) only as far as it takes to reach
    /// ``minimumMarkContrast`` on the bare row and on the selected and pressed rows.
    /// - Parameter mark: The status mark.
    /// - Returns: The mark's opaque color.
    public func statusDot(_ mark: StatusDotHue) -> ThemeRGB {
        let r0 = windowBackground.withAlpha(1)
        let l0 = r0.relativeLuminance
        let l1 = selectionFill.composited(over: r0).relativeLuminance
        let l2 = pressedFill.composited(over: r0).relativeLuminance
        let start: ThemeRGB
        if case .attention = mark { start = attention.withAlpha(1) } else { start = mark.hue(isDark: isDark) }
        let pole: ThemeRGB = l0 < 0.18 ? .white : .black
        let minContrast = ThemeTokens.minimumMarkContrast
        @inline(__always)
        func reads(_ candidate: ThemeRGB) -> Bool {
            let lum = candidate.relativeLuminance
            return contrastRatio(lum, l0) >= minContrast
                && contrastRatio(lum, l1) >= minContrast
                && contrastRatio(lum, l2) >= minContrast
        }
        var step = 0.0
        var candidate = start
        while step < 1, !reads(candidate) {
            step += 0.02
            candidate = start.mixed(toward: pole, step)
        }
        return candidate
    }
}
