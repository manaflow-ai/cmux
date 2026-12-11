import CmuxNextDesignTokens
import CmuxTheme

public extension ThemeScope {
    /// Applies a temporary override derived from an opaque website header color (`0xAARRGGBB`)
    /// with high-contrast dark or light foreground ink, or clears it when `argb` is nil.
    func setSiteChromeOverride(argb: UInt32?, animated: Bool) {
        guard let argb else {
            setOverride(nil, input: nil, animated: animated)
            return
        }
        let bg = ThemeRGB(hex: argb & 0x00FF_FFFF)
        let isDark = bg.relativeLuminance < 0.179
        let fg = isDark ? ThemeRGB(hex: 0xF2F3F5) : ThemeRGB(hex: 0x1D1F23)
        let input = ThemeInput(background: bg, foreground: fg, backgroundOpacity: 1, backgroundBlur: 0)
        setOverride(ThemeSpec("Site Chrome"), input: input, animated: animated)
    }
}
