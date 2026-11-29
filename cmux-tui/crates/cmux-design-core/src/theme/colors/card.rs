//! The card material: CmuxNextDesign/CardMaterial.swift.

use crate::tokens::color::Rgb;
use crate::tokens::group::MINIMUM_TEXT_CONTRAST;
use cmux_theme_tokens::ThemeTokens;

/// `CardMaterial.defaultMinimumOpacity` (CardMaterial.swift:30).
pub const DEFAULT_MINIMUM_OPACITY: f64 = 0.9;

/// A card's fill, the opacity its text reads at, and its rim (Swift `CardMaterial`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CardMaterial {
    pub fill: Rgb,
    pub opacity: f64,
    pub rim: Rgb,
}

impl CardMaterial {
    /// `init(fill:inks:minimumOpacity:isDark:)` (CardMaterial.swift:47-51).
    pub fn new(fill: Rgb, inks: &[Rgb], minimum_opacity: f64, is_dark: bool) -> Self {
        let opaque = fill.with_alpha(1.0);
        let inks: Vec<Rgb> = inks.iter().map(|i| i.with_alpha(1.0)).collect();
        CardMaterial {
            fill: opaque,
            opacity: Self::opacity(opaque, &inks, minimum_opacity),
            // `(inks.first ?? fill).withAlpha(...)`: the alpha is replaced, so the opaque copies match.
            rim: inks.first().copied().unwrap_or(fill).with_alpha(if is_dark {
                0.18
            } else {
                0.14
            }),
        }
    }

    /// `init(_:lift:minimumOpacity:)` (CardMaterial.swift:59-62).
    pub fn for_tokens(tokens: &ThemeTokens, lift: f64, minimum_opacity: f64) -> Self {
        Self::new(
            tokens.opaque_overlay_fill(lift),
            &[tokens.text_primary, tokens.text_secondary],
            minimum_opacity,
            tokens.is_dark,
        )
    }

    /// `opacity(fill:inks:minimumOpacity:)` (CardMaterial.swift:66-76): the first whole percent
    /// from the minimum at which every ink reads over black and over white; else 1.
    pub fn opacity(fill: Rgb, inks: &[Rgb], minimum_opacity: f64) -> f64 {
        let start = (minimum_opacity.max(0.0).min(1.0) * 100.0).round() as i64;
        for percent in start..100 {
            let alpha = percent as f64 / 100.0;
            let tint = fill.with_alpha(alpha);
            if inks.iter().all(|ink| worst_contrast(*ink, tint) >= MINIMUM_TEXT_CONTRAST) {
                return alpha;
            }
        }
        1.0
    }

    /// `tint` (CardMaterial.swift:40).
    pub fn tint(&self) -> Rgb {
        self.fill.with_alpha(self.opacity)
    }
}

/// The ink's contrast on the tint over black and over white, whichever is lower
/// (`TooltipSurface.worstContrast`, the same math as `hover::TooltipSurface::worst_contrast`).
fn worst_contrast(ink: Rgb, tint: Rgb) -> f64 {
    ink.contrast(tint.composited(Rgb::BLACK)).min(ink.contrast(tint.composited(Rgb::WHITE)))
}
