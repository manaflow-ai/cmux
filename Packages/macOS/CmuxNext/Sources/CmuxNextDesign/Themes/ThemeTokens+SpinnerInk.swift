public import CmuxNextDesignTokens

extension ThemeTokens {
    /// The loading spinner's ink: ``textPrimary`` at 66% (a quieter mark than text), made more
    /// opaque only as far as it takes to reach ``minimumMarkContrast`` on the bare row and on the
    /// hovered, selected and pressed rows. A fixed 66% fell under 3:1 in low-contrast themes.
    public var spinnerInk: ThemeRGB {
        let r0 = windowBackground.withAlpha(1)
        let r1 = hoverFill.composited(over: r0)
        let r2 = selectionFill.composited(over: r0)
        let r3 = pressedFill.composited(over: r0)
        let l0 = r0.relativeLuminance
        let l1 = r1.relativeLuminance
        let l2 = r2.relativeLuminance
        let l3 = r3.relativeLuminance
        let minContrast = ThemeTokens.minimumMarkContrast
        @inline(__always)
        func reads(_ share: Double) -> Bool {
            let ink = textPrimary.withAlpha(textPrimary.alpha * share)
            return contrastRatio(ink.composited(over: r0).relativeLuminance, l0) >= minContrast
                && contrastRatio(ink.composited(over: r1).relativeLuminance, l1) >= minContrast
                && contrastRatio(ink.composited(over: r2).relativeLuminance, l2) >= minContrast
                && contrastRatio(ink.composited(over: r3).relativeLuminance, l3) >= minContrast
        }
        var share = 0.66
        while share < 1, !reads(share) { share = min(1, share + 0.02) }
        return textPrimary.withAlpha(textPrimary.alpha * share)
    }
}
