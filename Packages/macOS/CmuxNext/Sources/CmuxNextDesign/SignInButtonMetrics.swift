public import CoreGraphics

/// The sizes of the one Sign In button (``SignInButton``) at one density.
///
/// Every place that tells a person to sign in shows this button (Lawrence, msg 3790: "everywhere we
/// say sign in, we need to have a button for signing in"). Its sizes come from the density tokens,
/// so it sits with the controls around it at every density: a control's height (`controlHeight`), the
/// density's spacing and its body text. Its corner is a control's (`Metrics.controlCornerRadius`, two
/// levels inside the one corner radius), which the caller passes.
///
/// ```swift
/// let metrics = SignInButtonMetrics(density: DensityPreset.compact.tokens, cornerRadius: Metrics.controlCornerRadius)
/// metrics.height // 25: Compact is Default scaled by 0.9
/// ```
public nonisolated struct SignInButtonMetrics: Equatable, Sendable, Decodable {
    /// The button's height: a control's height at the density (25 pt at Compact, 22 at Ultra-compact).
    public var height: CGFloat
    /// The room on each side of the title.
    public var paddingX: CGFloat
    /// The fill's corner radius: a tab's, as every button (`Metrics.buttonCornerRadius`).
    public var cornerRadius: CGFloat
    /// The title's size in points: the density's body text.
    public var textSize: CGFloat

    /// The sizes at `density`, times `scale` (the interface scale; 1 keeps them): cmux-design-core's
    /// `tokens.chrome_sign_in_button` (tokens/chrome/small_looks.rs).
    /// - Parameters:
    ///   - density: The density to read (``DensityTokens/active`` for the app's).
    ///   - cornerRadius: The fill's corner, already scaled: `Metrics.buttonCornerRadius` in the app.
    ///   - scale: The interface scale, `Metrics.scale` in the app; 1 in tests.
    public init(density: DensityTokens, cornerRadius: CGFloat, scale: CGFloat = 1) {
        self.init(density: density, cornerRadius: cornerRadius, scale: scale, cache: nil)
    }

    init(density: DensityTokens, cornerRadius: CGFloat, scale: CGFloat = 1, cache: DesignCore.Cache?) {
        struct Ask: Encodable, Hashable, Sendable { var density: DensityTokens, cornerRadius, scale: CGFloat }
        let request = Ask(density: density, cornerRadius: cornerRadius, scale: scale)
        let fallback = SignInButtonMetrics(height: 24, paddingX: 10, cornerRadius: cornerRadius, textSize: 12) // radius-allow: the caller's Metrics.buttonCornerRadius, passed through
        if let cache {
            self = cache.value("tokens.chrome_sign_in_button", request, else: fallback)
        } else {
            self = DesignCore.value("tokens.chrome_sign_in_button", request, else: fallback)
        }
    }

    /// Makes metrics from exact values.
    public init(height: CGFloat, paddingX: CGFloat, cornerRadius: CGFloat, textSize: CGFloat) {
        (self.height, self.paddingX, self.cornerRadius, self.textSize) = (height, paddingX, cornerRadius, textSize)
    }
}
