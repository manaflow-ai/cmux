/// WCAG 2 contrast ratio from two precomputed relative luminances (`ThemeRGB.relativeLuminance`),
/// bit-for-bit identical to `ThemeRGB.contrast(with:)` without recomputing loop-invariant `pow` calls.
@inline(__always)
nonisolated func contrastRatio(_ a: Double, _ b: Double) -> Double {
    (max(a, b) + 0.05) / (min(a, b) + 0.05)
}
